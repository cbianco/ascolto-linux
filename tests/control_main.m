#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#include "ascolto/macos_control.h"
#include "ascolto/retranscribe.h"
#include "ascolto/deferred_store.h"
#import "../src/macos/player.h"
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <math.h>
#include <sqlite3.h>

/* No microphone is opened by this test. */
void ascolto_macos_capture_finish_session(ascolto_macos_capture_t *capture, uint64_t generation) {
    (void)capture; (void)generation;
}

static NSDictionary *query(const char *path, const char *command) {
    int client = socket(AF_UNIX, SOCK_STREAM, 0);
    int one = 1;
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    snprintf(address.sun_path, sizeof(address.sun_path), "%s", path);
    struct timeval timeout = {.tv_sec = 2};
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    if (connect(client, (struct sockaddr *)&address, sizeof(address))) { close(client); return nil; }
    write(client, command, strlen(command));
    NSMutableData *data = [NSMutableData data];
    char bytes[2048];
    ssize_t count;
    while ((count = read(client, bytes, sizeof(bytes))) > 0) [data appendBytes:bytes length:(NSUInteger)count];
    close(client);
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}

/* Recover real AAC streams from an asymmetric capture and open both with the playback decoder. */
static void recover_channels(ascolto_config_t *config, NSString *folder, int micFrames, int sysFrames, BOOL checkCommand) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *audio = [folder stringByAppendingPathComponent:@"Audio"];
    NSString *data = [folder stringByAppendingPathComponent:@"Data"];
    for (NSString *dir in @[audio, data])
        assert([fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL]);
    NSString *md = [folder stringByAppendingPathComponent:@"transcript.md"];
    NSString *jsonl = [data stringByAppendingPathComponent:@"transcript.jsonl"];
    assert([@"Synthetic transcript" writeToFile:md atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    NSString *archive = [audio stringByAppendingPathComponent:@"recording.m4a"];
    ascolto_db_session_t call = {.started_at_ms=ascolto_db_now_ms(), .capture_backend="coreaudio"};
    int64_t session = 0;
    assert(!ascolto_storage_session(config->config_path, &call, md.fileSystemRepresentation, jsonl.fileSystemRepresentation, &session));
    assert(!ascolto_storage_artifact(config->config_path, session, "audio_m4a", archive.fileSystemRepresentation, "pending"));
    NSArray *raw = @[[audio stringByAppendingPathComponent:@".mic.f32"], [audio stringByAppendingPathComponent:@".sys.f32"]];
    int frames[] = {micFrames, sysFrames};
    for (int ch = 0; ch < 2; ch++) {
        FILE *out = fopen([raw[ch] fileSystemRepresentation], "wb"); assert(out);
        for (int i = 0; i < frames[ch]; i++) {
            float sample = .2f * sinf(2 * M_PI * 440 * i / 16000);
            assert(fwrite(&sample, sizeof(sample), 1, out) == 1);
        }
        assert(!fclose(out));
    }
    assert(!ascolto_archive_finalize(config, [raw[0] fileSystemRepresentation], [raw[1] fileSystemRepresentation],
                                     archive.fileSystemRepresentation, md.fileSystemRepresentation));
    ascolto_archive_wait();
    for (NSString *path in raw) assert(![fm fileExistsAtPath:path]);
    NSArray *names = @[@"microphone.m4a", @"call.m4a"];
    for (int ch = 0; ch < 2; ch++) {
        NSURL *url = [NSURL fileURLWithPath:[audio stringByAppendingPathComponent:names[ch]]];
        AVAudioFile *file = [[AVAudioFile alloc] initForReading:url error:NULL];
        assert(file.length == 16000 && file.processingFormat.channelCount == 1);
        AVAudioPCMBuffer *pcm = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:16000];
        assert([file readIntoBuffer:pcm error:NULL] && pcm.frameLength == 16000);
        double energy = 0;
        for (int i = 12000; i < 16000; i++) energy += pow(pcm.floatChannelData[0][i], 2);
        if (frames[ch] == 16000) assert(energy > 10);
        else assert(energy < .001);
    }
    ascolto_db_t *store = NULL;
    assert(!ascolto_storage_open(config->config_path, &store));
    sqlite3_stmt *rows = NULL;
    assert(!sqlite3_prepare_v2(ascolto_db_sqlite(store),
        "SELECT count(*),sum(state='ready') FROM artifacts WHERE session_id=? AND kind LIKE 'audio_%'", -1, &rows, NULL));
    sqlite3_bind_int64(rows, 1, session);
    assert(sqlite3_step(rows) == SQLITE_ROW && sqlite3_column_int(rows, 0) == 2 && sqlite3_column_int(rows, 1) == 2);
    sqlite3_finalize(rows); ascolto_db_close(store);
    NSArray *paths = @[[audio stringByAppendingPathComponent:names[0]], [audio stringByAppendingPathComponent:names[1]]];
    assert([AscoltoCallPlayer renderPaths:paths from:.5 frames:4000].frameLength == 4000);
    assert(!ascolto_storage_state(config->config_path, session, "completed", NULL));
    ascolto_local_models_snapshot_t catalog = {0};
    snprintf(catalog.models[0].id, sizeof(catalog.models[0].id), "whistle");
    catalog.models[0].state = ASCOLTO_MODEL_INCLUDED;
    int64_t jobID = 0;
    char error[80] = "";
    assert(!ascolto_retranscribe_enqueue(config->config_path, &catalog, session, "whistle", "it",
                                         NULL, NULL, &jobID, error, sizeof(error)));
    ascolto_deferred_store_t *queue = NULL;
    ascolto_deferred_job_t job = {0};
    assert(!ascolto_deferred_store_open(config->config_path, &queue));
    assert(!ascolto_deferred_get(queue, jobID, &job) && job.sample_count == 16000);
    ascolto_deferred_job_clear(&job);
    ascolto_deferred_store_close(queue);
    if (!checkCommand) return;
    for (int old = 0; old <= 1; old++) {
        if (old) {
            /* Convert the fixture to the pre-upgrade layout using a genuine stereo encode. */
            NSTask *task = [NSTask new]; task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
            task.arguments = @[@"ffmpeg", @"-nostdin", @"-v", @"error", @"-i", [audio stringByAppendingPathComponent:names[0]],
                               @"-ac", @"2", archive];
            assert([task launchAndReturnError:NULL]); [task waitUntilExit]; assert(task.terminationStatus == 0);
            for (NSString *name in names) assert([fm removeItemAtPath:[audio stringByAppendingPathComponent:name] error:NULL]);
        }
        NSString *work = [audio stringByAppendingPathComponent:@"recording_recap"];
        NSString *source = [work stringByAppendingPathComponent:@"source.json"];
        NSString *command = [NSString stringWithFormat:@"PREPARE_RECAP %@\n", md];
        assert([query(config->control_socket, command.UTF8String)[@"ok"] boolValue]);
        for (int i = 0; i < 500 && ![fm fileExistsAtPath:source]; i++) usleep(10000);
        NSData *bytes = [NSData dataWithContentsOfFile:source]; assert(bytes);
        NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:NULL];
        assert(old ? manifest[@"archive"] != nil : [manifest[@"channels"] count] == 2);
        for (NSString *flac in @[@"mic.flac", @"sys.flac"]) {
            NSURL *url = [NSURL fileURLWithPath:[work stringByAppendingPathComponent:flac]];
            AVAudioFile *file = [[AVAudioFile alloc] initForReading:url error:NULL];
            assert(file.length >= 16000 && file.processingFormat.channelCount == 1);
        }
        assert([fm removeItemAtPath:source error:NULL]);
    }
}

int main(void) {
    @autoreleasepool {
        char directory[] = "/tmp/ascolto-control-XXXXXX";
        if (!mkdtemp(directory)) return 1;
        ascolto_config_t config;
        ascolto_config_init_defaults(&config);
        config.auto_trigger_mic = false;
        config.save_audio = false;
        snprintf(config.output_dir, sizeof(config.output_dir), "%s", directory);
        snprintf(config.config_path, sizeof(config.config_path), "%s/config.json", directory);
        snprintf(config.keywords_path, sizeof(config.keywords_path), "%s/keywords.txt", directory);
        snprintf(config.control_socket, sizeof(config.control_socket), "%s/control.sock", directory);
        snprintf(config.recap_python, sizeof(config.recap_python), "%s/quoted \"python", directory);
        ascolto_config_save(&config, NULL);
        ascolto_live_app_t *app = calloc(1, sizeof(*app));
        if (!app || ascolto_live_app_init(app, NULL, config.config_path)) return 1;
        int failures = strcmp(app->config.recap_python, config.recap_python) != 0;
        dispatch_queue_t actions = dispatch_queue_create("ascolto.test.actions", DISPATCH_QUEUE_SERIAL);
        ascolto_control_t *control = ascolto_control_start(app, actions);
        if (!control) return 1;
        struct stat socket_info;
        stat(config.control_socket, &socket_info);
        if ((socket_info.st_mode & 0777) != 0600) failures++;
        if (ascolto_control_start(app, actions)) failures++;
        /* Content-free capture/model diagnostics must stay readable even while
           session preparation or inference owns the processing lock. */
        app->mic_chunks.total_samples_processed = 320;
        app->sys_chunks.total_samples_processed = 640;
        app->capture_dropped_samples = 160;
        app->transcription_error = true;
        app->last_mic_rms_db = -25;
        app->last_sys_rms_db = -30;
        ascolto_live_app_on_mic_hardware_change(app, true, "Test input");
        pthread_mutex_lock(&app->lock);
        __block NSDictionary *mutation;
        dispatch_group_t clients = dispatch_group_create();
        dispatch_group_async(clients, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            mutation = query(config.control_socket, "SET_LANG en\n");
        });
        /* A mutation can be blocked by processing; a second connection reads the snapshot. */
        CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        NSDictionary *snapshot = query(config.control_socket, "STATUS\n");
        double milliseconds = (CFAbsoluteTimeGetCurrent() - started) * 1000;
        if (![snapshot[@"ok"] boolValue] || milliseconds > 100) failures++;
        if (![snapshot[@"mic_active"] boolValue] || ![snapshot[@"transcription_error"] boolValue] ||
            [snapshot[@"mic_samples"] longLongValue] != 320 || [snapshot[@"sys_samples"] longLongValue] != 640 ||
            [snapshot[@"capture_dropped_samples"] longLongValue] != 160 ||
            [snapshot[@"mic_rms_db"] doubleValue] != -25 || [snapshot[@"sys_rms_db"] doubleValue] != -30 ||
            ![snapshot[@"local_model"] isEqualToString:@"whistle"] ||
            ![snapshot[@"local_model_state"] isEqualToString:@"INCLUDED"] ||
            [snapshot[@"local_model_loading"] boolValue] ||
            [snapshot[@"deferred_transcription"][@"enabled"] boolValue]) failures++;
        pthread_mutex_unlock(&app->lock);
        if (dispatch_group_wait(clients, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) failures++;
        if (![mutation[@"ok"] boolValue] || ![query(config.control_socket, "STATUS\n")[@"language"] isEqualToString:@"en"]) failures++;
        if ([query(config.control_socket, "SET_LANG invalid\n")[@"ok"] boolValue]) failures++;
        app->transcription_error = false;
        app->capture_dropped_samples = 0;
        ascolto_live_app_on_mic_hardware_change(app, false, "Test input");
        if (![query(config.control_socket, "START\n")[@"recording"] boolValue]) failures++;
        if (![query(config.control_socket, "STOP\n")[@"state"] isEqualToString:@"IDLE"]) failures++;
        if ([query(config.control_socket, "LOCAL_QUEUE_CANCEL 1\n")[@"ok"] boolValue]) failures++;
        app->deferred_worker = ascolto_deferred_start(app);
        if (!app->deferred_worker) failures++;
        else {
            ascolto_deferred_snapshot_t queue = {0};
            for (int attempt = 0; attempt < 500; ++attempt) {
                ascolto_deferred_snapshot(app->deferred_worker, &queue);
                if (queue.available || queue.error_code[0]) break;
                usleep(10000);
            }
            if (!queue.available) failures++;
            /* Neither STATUS nor queue command enqueueing may wait for a
               transcription/session lock or a busy database writer. */
            ascolto_db_t *writer = NULL;
            if (ascolto_storage_open(config.config_path, &writer)) failures++;
            else {
                if (sqlite3_exec(ascolto_db_sqlite(writer), "BEGIN IMMEDIATE", NULL, NULL, NULL)) failures++;
                pthread_mutex_lock(&app->lock);
                CFAbsoluteTime queue_started = CFAbsoluteTimeGetCurrent();
                NSDictionary *queued_snapshot = query(config.control_socket, "STATUS\n");
                NSDictionary *cancel = query(config.control_socket, "LOCAL_QUEUE_CANCEL 999\n");
                NSDictionary *retry = query(config.control_socket, "LOCAL_QUEUE_RETRY 999\n");
                double queue_ms = (CFAbsoluteTimeGetCurrent() - queue_started) * 1000;
                NSDictionary *deferred = queued_snapshot[@"deferred_transcription"];
                if (queue_ms > 100 || ![queued_snapshot[@"ok"] boolValue] ||
                    ![deferred[@"enabled"] boolValue] || ![deferred[@"available"] boolValue] ||
                    !deferred[@"state"] || !deferred[@"processed_frames"] || !deferred[@"queued_count"] ||
                    !deferred[@"failed_count"] || !deferred[@"cancel_job_id"] || !deferred[@"retry_job_id"] ||
                    ![cancel[@"ok"] boolValue] || ![retry[@"ok"] boolValue]) failures++;
                pthread_mutex_unlock(&app->lock);
                sqlite3_exec(ascolto_db_sqlite(writer), "ROLLBACK", NULL, NULL, NULL);
                ascolto_db_close(writer);
                printf("macOS deferred queue snapshot/commands during locked processing/storage: %.2f ms\n", queue_ms);
            }
            if ([query(config.control_socket, "LOCAL_QUEUE_CANCEL\n")[@"ok"] boolValue] ||
                [query(config.control_socket, "LOCAL_QUEUE_RETRY -1\n")[@"ok"] boolValue] ||
                [query(config.control_socket, "LOCAL_QUEUE_RETRY 9junk\n")[@"ok"] boolValue]) failures++;
            ascolto_deferred_stop(app->deferred_worker);
            app->deferred_worker = NULL;
        }
        snprintf(app->config.recap_python, sizeof(app->config.recap_python), "python3");
        ascolto_live_app_publish_snapshot(app);
        int lengths[][2] = {{0, 16000}, {8000, 16000}, {16000, 0}, {16000, 8000}};
        for (int i = 0; i < 4; i++) {
            NSString *folder = [@(directory) stringByAppendingPathComponent:[NSString stringWithFormat:@"Recovered-%d", i]];
            recover_channels(&config, folder, lengths[i][0], lengths[i][1], i == 3);
        }
        ascolto_control_stop(control);
        if (!access(config.control_socket, F_OK)) failures++;
        FILE *file = fopen(config.control_socket, "w");
        fputs("keep", file); fclose(file);
        if (ascolto_control_start(app, actions)) failures++;
        if (access(config.control_socket, F_OK)) failures++;
        /* Finalize paths containing shell metacharacters: the call keeps its two
           sides as mono files in that folder and no stereo archive. */
        char mic_path[512], sys_path[512], archive_path[512], md_path[512];
        snprintf(mic_path, sizeof(mic_path), "%s/mic.f32", directory);
        snprintf(sys_path, sizeof(sys_path), "%s/sys.f32", directory);
        snprintf(archive_path, sizeof(archive_path), "%s/call 'quoted' $(unused).m4a", directory);
        snprintf(md_path, sizeof(md_path), "%s/call 'quoted' $(unused).md", directory);
        FILE *mic = fopen(mic_path, "wb"), *sys = fopen(sys_path, "wb");
        for (int i = 0; i < 16000; i++) {
            float left = 0.2f * sinf(2 * 3.14159265f * 440 * i / 16000);
            float right = 0.2f * sinf(2 * 3.14159265f * 880 * i / 16000);
            fwrite(&left, sizeof(left), 1, mic); fwrite(&right, sizeof(right), 1, sys);
        }
        fclose(mic); fclose(sys);
        char jsonl_path[512];snprintf(jsonl_path,sizeof(jsonl_path),"%s/call 'quoted' $(unused).jsonl",directory);
        ascolto_db_session_t stored={.started_at_ms=ascolto_db_now_ms(),.capture_backend="coreaudio"};int64_t stored_id=0;
        if(ascolto_storage_session(config.config_path,&stored,md_path,jsonl_path,&stored_id))failures++;
        if (ascolto_archive_finalize(&config, mic_path, sys_path, archive_path, md_path)) failures++;
        ascolto_archive_wait();
        if (!access(archive_path, F_OK) || !access(mic_path, F_OK) || !access(sys_path, F_OK)) {
            fprintf(stderr, "stereo archive written or raw channels left behind\n");
            failures++;
        }
        /* Each side of the call is kept as its own playable mono file, registered
           under the per-channel kinds. */
        NSString *folder = [[NSString stringWithUTF8String:archive_path] stringByDeletingLastPathComponent];
        for (NSString *name in @[@"microphone.m4a", @"call.m4a"]) {
            NSString *path = [folder stringByAppendingPathComponent:name];
            AVAudioFile *channel = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:path] error:NULL];
            struct stat info;
            if (!channel || channel.fileFormat.channelCount != 1 || channel.length < 14000 ||
                stat(path.fileSystemRepresentation, &info) || (info.st_mode & 0777) != 0600) {
                fprintf(stderr, "missing or invalid separate channel archive %s\n", name.UTF8String);
                failures++;
            }
        }
        if (!access([[folder stringByAppendingPathComponent:@"microphone.m4a.partial.m4a"] fileSystemRepresentation], F_OK) ||
            !access([[folder stringByAppendingPathComponent:@"call.m4a.partial.m4a"] fileSystemRepresentation], F_OK)) failures++;
        ascolto_db_t *archive_db = NULL;
        if (ascolto_storage_open(config.config_path, &archive_db)) failures++;
        else {
            sqlite3_stmt *query = NULL;
            int registered = 0;
            if (sqlite3_prepare_v2(ascolto_db_sqlite(archive_db),
                    "SELECT kind,path FROM artifacts WHERE session_id=?1 AND state='ready'"
                    " AND kind IN ('audio_m4a','audio_mic_flac','audio_sys_flac')", -1, &query, NULL) == SQLITE_OK) {
                sqlite3_bind_int64(query, 1, stored_id);
                while (sqlite3_step(query) == SQLITE_ROW) {
                    const char *kind = (const char *)sqlite3_column_text(query, 0);
                    NSString *path = [NSString stringWithUTF8String:(const char *)sqlite3_column_text(query, 1)];
                    NSString *expected = !strcmp(kind, "audio_mic_flac") ? @"microphone.m4a"
                        : !strcmp(kind, "audio_sys_flac") ? @"call.m4a" : nil;
                    if (expected && [path.lastPathComponent isEqual:expected]) registered++;
                    else registered = -100;
                }
            }
            sqlite3_finalize(query);
            ascolto_db_close(archive_db);
            if (registered != 2) { fprintf(stderr, "channel files not registered\n"); failures++; }
        }
        ascolto_live_app_free(app);
        free(app);
        printf("macOS CLI/snapshot/socket regressions: %d failures (STATUS %.2f ms)\n", failures, milliseconds);
        return failures ? 1 : 0;
    }
}
