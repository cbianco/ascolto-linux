#include "ascolto/ai_settings.h"
#include "ascolto/storage.h"
#include "ascolto.h"
#include <AudioToolbox/AudioToolbox.h>
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <limits.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;
static pthread_mutex_t archive_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t archive_condition = PTHREAD_COND_INITIALIZER;
static unsigned archive_jobs;

void ascolto_archive_wait(void) {
    pthread_mutex_lock(&archive_mutex);
    while (archive_jobs) pthread_cond_wait(&archive_condition, &archive_mutex);
    pthread_mutex_unlock(&archive_mutex);
}

/* No shell expansion: artifact paths and vocabulary are passed as argv values. */
static int spawn_command(char *const arguments[], const char *log_path, pid_t *pid) {
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, log_path ? log_path : "/dev/null",
                                   O_WRONLY | O_CREAT | O_APPEND, 0600);
    posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO);
    int result = posix_spawn(pid, "/usr/bin/env", &actions, NULL, arguments, environ);
    posix_spawn_file_actions_destroy(&actions);
    return result;
}

static int wait_command(pid_t pid) {
    int status;
    while (waitpid(pid, &status, 0) < 0) { if (errno != EINTR) return -1; }
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

/* The native compressor and legacy recap process can outlive their launching
 * worker. Reserve the same per-session file checked by call deletion, and
 * resolve the transcript under the SQLite writer reservation. */
static int reserve_archive(const ascolto_config_t *config, const char *md, bool standalone) {
    ascolto_db_t *store = NULL;
    if (ascolto_storage_open(config->config_path, &store)) return -1;
    sqlite3_stmt *q = NULL;
    int fd = -1;
    const char *sql = "SELECT session_id FROM artifacts WHERE path=? AND kind='transcript_md'";
    sqlite3 *db = ascolto_db_sqlite(store);
    char normalized[PATH_MAX];
    const char *path = realpath(md, normalized) ? normalized : md;
    if (!ascolto_db_begin(store) && sqlite3_prepare_v2(db, sql, -1, &q, NULL) == SQLITE_OK) {
        sqlite3_bind_text(q, 1, path, -1, SQLITE_TRANSIENT);
        int row = sqlite3_step(q);
        if (row == SQLITE_ROW) {
            char lock[PATH_MAX];
            const char *database = sqlite3_db_filename(db, "main");
            const char *slash = strrchr(database, '/');
            int size = slash ? snprintf(lock, sizeof(lock), "%.*s/.session-%lld-archive.lock",
                (int)(slash - database), database, sqlite3_column_int64(q,0)) : -1;
            if (size > 0 && (size_t)size < sizeof(lock)) {
                fd = open(lock, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
                if (fd >= 0 && flock(fd, LOCK_SH | LOCK_NB)) { close(fd); fd = -1; }
            }
        }
        if (standalone && row == SQLITE_DONE) {
            /* The CLI also accepts an unindexed local transcript. A file still
             * queued for deletion is not such an import. */
            sqlite3_stmt *pending = NULL;
            const char *journal = "SELECT 1 FROM native_settings n, json_each(CASE WHEN "
                "n.key GLOB 'macos.trash.*' THEN n.value ELSE '{}' END) t, json_each(t.value,'$.files') f WHERE f.key=? LIMIT 1";
            if (sqlite3_prepare_v2(db, journal, -1, &pending, NULL) == SQLITE_OK) {
                sqlite3_bind_text(pending, 1, path, -1, SQLITE_TRANSIENT);
                if (sqlite3_step(pending) == SQLITE_DONE) fd = open(md, O_RDONLY | O_CLOEXEC);
            }
            sqlite3_finalize(pending);
        }
        sqlite3_finalize(q);
        ascolto_db_rollback(store);
    }
    ascolto_db_close(store);
    return fd;
}

typedef struct {
    pid_t pid;
    int lock;
} recap_process_t;

static void *reap(void *argument) {
    recap_process_t *process = argument;
    int result = wait_command(process->pid);
    close(process->lock);
    free(process);
    ascolto_diagnostic("Recap process completed result=%d", result);
    return NULL;
}

int ascolto_recap_start(const ascolto_config_t *config, const char *md_path, bool mp3_only, bool prepare_only) {
    char archive[1024], script[2300], interpreter[2300], log_path[1024], keywords[2048];
    if (!config || !md_path || !md_path[0] || strlen(md_path) >= sizeof(archive) - 4) return -1;
    snprintf(archive, sizeof(archive), "%s", md_path);
    char *suffix = strrchr(archive, '.');
    if (!suffix || strcmp(suffix, ".md")) return -1;
    snprintf(suffix, sizeof(archive) - (size_t)(suffix - archive), ".m4a");
    bool can_prepare = access(archive, R_OK) == 0;
    const char *name = strrchr(md_path, '/');
    if (name && !strcmp(name + 1, "transcript.md")) {
        char folder[1024], mic[1100], sys[1100];
        if (snprintf(folder, sizeof(folder), "%.*s/Audio", (int)(name - md_path), md_path) >= (int)sizeof(folder) ||
            snprintf(archive, sizeof(archive), "%s/recording.m4a", folder) >= (int)sizeof(archive)) return -1;
        ascolto_archive_channel_paths(folder, mic, sys, sizeof(mic));
        can_prepare = access(archive, R_OK) == 0 || (access(mic, R_OK) == 0 && access(sys, R_OK) == 0);
    }
    if ((!mp3_only && !can_prepare) || ascolto_ai_worker_paths("recap.py", script, sizeof(script), interpreter, sizeof(interpreter))) return -1;
    snprintf(log_path, sizeof(log_path), "%s", config->config_path);
    char *slash = strrchr(log_path, '/');
    if (slash) snprintf(slash + 1, sizeof(log_path) - (size_t)(slash + 1 - log_path), "recap.log");
    else snprintf(log_path, sizeof(log_path), "recap.log");
    ascolto_config_load_keywords(config, keywords, sizeof(keywords));
    if (strcmp(config->recap_python, "python3"))
        snprintf(interpreter, sizeof(interpreter), "%s", config->recap_python);
    char environment_path[4096];
    snprintf(environment_path, sizeof(environment_path), "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:%s", getenv("PATH") ?: "");
    char *arguments[24] = {"env", environment_path, "PYTHONDONTWRITEBYTECODE=1", interpreter, "-B",
        script, "--archive", archive, "--language", (char *)config->language, "--keywords", keywords, NULL};
    int next = 12;
    if (mp3_only) arguments[next++] = "--mp3-only";
    if (prepare_only) arguments[next++] = "--prepare-only";
    if (config->recap_tts) arguments[next++] = "--tts";
    arguments[next] = NULL;
    recap_process_t *process = malloc(sizeof(*process));
    if (!process) return -1;
    process->lock = reserve_archive(config, md_path, true);
    if (process->lock < 0) { free(process); return -1; }
    int result = spawn_command(arguments, log_path, &process->pid);
    if (result) { close(process->lock); free(process); return -1; }
    pthread_t thread;
    if (pthread_create(&thread, NULL, reap, process)) { reap(process); return -1; }
    pthread_detach(thread);
    return 0;
}

typedef struct {
    ascolto_config_t config;
    char mic[512], sys[512], archive[512], md[512];
    int lock;
} archive_job_t;

static int64_t raw_frame_count(const char *path) {
    struct stat raw;
    if (stat(path, &raw) || !S_ISREG(raw.st_mode) || raw.st_size % sizeof(float)) return -1;
    return raw.st_size / sizeof(float);
}

/* Check the same native decoder used by historical playback before retiring PCM. */
static bool archive_matches(const char *path, int64_t frames) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, strlen(path), false);
    ExtAudioFileRef file = NULL;
    if (!url) return false;
    OSStatus rc = ExtAudioFileOpenURL(url, &file);
    CFRelease(url);
    if (rc) return false;
    AudioStreamBasicDescription format = {0};
    UInt32 size = sizeof(format);
    SInt64 length = 0;
    rc = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &format);
    size = sizeof(length);
    bool valid = !rc && format.mChannelsPerFrame == 1 && format.mSampleRate == ASCOLTO_SAMPLE_RATE &&
        !ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &size, &length) && length == frames;
    if (valid) {
        AudioStreamBasicDescription pcm = {.mSampleRate = ASCOLTO_SAMPLE_RATE, .mFormatID = kAudioFormatLinearPCM,
            .mFormatFlags = kAudioFormatFlagsNativeFloatPacked, .mBytesPerPacket = sizeof(float), .mFramesPerPacket = 1,
            .mBytesPerFrame = sizeof(float), .mChannelsPerFrame = 1, .mBitsPerChannel = 32};
        valid = !ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, sizeof(pcm), &pcm);
        float sample;
        AudioBufferList buffer = {.mNumberBuffers = 1, .mBuffers = {{1, sizeof(sample), &sample}}};
        UInt32 count = 1;
        valid = valid && !ExtAudioFileSeek(file, length - 1) && !ExtAudioFileRead(file, &count, &buffer) && count == 1;
    }
    ExtAudioFileDispose(file);
    return valid;
}

static void *finalize_archive(void *argument) {
    archive_job_t *job = argument;
    char folder[512], channel[2][600], temporary[2][640];
    snprintf(folder, sizeof(folder), "%s", job->archive);
    char *slash = strrchr(folder, '/');
    if (slash) *slash = '\0'; else snprintf(folder, sizeof(folder), ".");
    ascolto_archive_channel_paths(folder, channel[0], channel[1], sizeof(channel[0]));
    for (int i = 0; i < 2; i++)
        snprintf(temporary[i], sizeof(temporary[i]), "%s.partial.m4a", channel[i]);
    int64_t mic_frames = raw_frame_count(job->mic), sys_frames = raw_frame_count(job->sys);
    int64_t frames = mic_frames > sys_frames ? mic_frames : sys_frames;
    char padding[64];
    snprintf(padding, sizeof(padding), "apad=whole_len=%lld", (long long)frames);
    char *arguments[] = {"env", "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "ffmpeg",
        "-nostdin", "-y", "-v", "error", "-f", "f32le", "-ar", "16000", "-ac", "1", "-i", job->mic,
        "-f", "f32le", "-ar", "16000", "-ac", "1", "-i", job->sys,
        "-map", "0:a", "-af", padding, "-c:a", "aac", "-b:a", "24k", "-movie_timescale", "16000", temporary[0],
        "-map", "1:a", "-af", padding, "-c:a", "aac", "-b:a", "24k", "-movie_timescale", "16000", temporary[1], NULL};
    pid_t pid;
    int result = frames <= 0 || mic_frames < 0 || sys_frames < 0 ? -1 : spawn_command(arguments, NULL, &pid);
    if (!result) result = wait_command(pid);
    for (int i = 0; !result && i < 2; i++)
        if (!archive_matches(temporary[i], frames) || chmod(temporary[i], 0600)) result = -1;
    if (!result) result = rename(temporary[0], channel[0]);
    if (!result && (result = rename(temporary[1], channel[1]))) unlink(channel[0]);
    for (int i = 0; i < 2; i++) unlink(temporary[i]);
    if (!result) {
        result = ascolto_storage_archive_channels(job->config.config_path, job->md, channel[0], channel[1], "ready");
        if (!result) {
            unlink(job->mic); unlink(job->sys);
            ascolto_ai_task_start(job->config.config_path, job->md, "automatic_audio");
        }
    } else {
        ascolto_storage_archive_channels(job->config.config_path, job->md, channel[0], channel[1], "failed");
    }
    ascolto_diagnostic("Archive finalization completed result=%d", result);
    close(job->lock);
    free(job);
    pthread_mutex_lock(&archive_mutex);
    archive_jobs--;
    pthread_cond_broadcast(&archive_condition);
    pthread_mutex_unlock(&archive_mutex);
    return NULL;
}

int ascolto_archive_finalize(const ascolto_config_t *config, const char *mic, const char *sys,
                            const char *archive, const char *md) {
    archive_job_t *job = calloc(1, sizeof(*job));
    if (!job) return -1;
    job->lock = reserve_archive(config, md, false);
    if (job->lock < 0) { free(job); return -1; }
    job->config = *config;
    snprintf(job->mic, sizeof(job->mic), "%s", mic);
    snprintf(job->sys, sizeof(job->sys), "%s", sys);
    snprintf(job->archive, sizeof(job->archive), "%s", archive);
    snprintf(job->md, sizeof(job->md), "%s", md);
    pthread_t thread;
    pthread_mutex_lock(&archive_mutex);
    archive_jobs++;
    pthread_mutex_unlock(&archive_mutex);
    if (pthread_create(&thread, NULL, finalize_archive, job)) {
        close(job->lock);
        free(job);
        pthread_mutex_lock(&archive_mutex);
        archive_jobs--;
        pthread_cond_broadcast(&archive_condition);
        pthread_mutex_unlock(&archive_mutex);
        return -1;
    }
    pthread_detach(thread);
    return 0;
}
