/* Feed the HAL callback directly and drain the real consumer without opening a device. */
#import "../src/capture_macos.c"
#include <assert.h>

int main(void) {
    @autoreleasepool {
        char directory[] = "/tmp/ascolto-tap-rate-XXXXXX";
        assert(mkdtemp(directory));
        NSString *root = @(directory);
        ascolto_diagnostics_init([root stringByAppendingPathComponent:@"config.json"].fileSystemRepresentation);
        ascolto_live_app_t *app = calloc(1, sizeof(*app)); assert(app);
        pthread_mutex_init(&app->lock, NULL);
        pthread_mutex_init(&app->snapshot_lock, NULL);
        ascolto_macos_capture_t cap = {.app = app, .buffer = ascolto_capture_buffer_create(80000)};
        assert(cap.buffer);
        pthread_mutex_init(&cap.stream_lock, NULL);
        pthread_mutex_init(&cap.ring_lock, NULL);
        pthread_cond_init(&cap.ring_cond, NULL);
        ring_reset(&cap, true);
        ca_sys_tap_t tap = {.app = app, .cap = &cap, .running = true};
        unsigned rates[] = {48000, 8000, 16000, 8000};
        for (int i = 0; i < 4; i++) {
            unsigned rate = rates[i];
            atomic_store(&tap.tap_sample_rate, rate);
            float *samples = calloc(rate, sizeof(*samples)); assert(samples);
            for (unsigned frame = 0; frame < rate; frame++) samples[frame] = .25f;
            AudioBufferList data = {.mNumberBuffers = 1, .mBuffers = {{1, rate * sizeof(float), samples}}};
            assert(!sys_tap_io_proc(0, NULL, &data, NULL, NULL, NULL, &tap));
            assert(ascolto_capture_buffer_available(cap.buffer, ASCOLTO_CHANNEL_SYS) == (i + 1) * ASCOLTO_SAMPLE_RATE);
            free(samples);
        }
        cap.producers_stopped = true;
        capture_worker_thread_fn(&cap);
        app->state = ASCOLTO_STATE_STOPPING;
        ascolto_macos_capture_finish_session(&cap, app->session_generation);
        NSString *path = [root stringByAppendingPathComponent:@"diagnostics.log"];
        BOOL reported = NO;
        for (int i = 0; i < 100 && !reported; i++) {
            NSString *log = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
            reported = [log containsString:@"SYS capture final peak=0.25000 samples=64000"];
            if (!reported) usleep(10000);
        }
        assert(reported);
        ascolto_capture_buffer_free(cap.buffer);
        free(app);
        puts("System tap: 48/8/16/8 kHz, 64,000 samples and a drained four-second peak PASS");
    }
    return 0;
}
