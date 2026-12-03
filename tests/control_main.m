#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#include "ascolto/macos_control.h"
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
