#include "ascolto/translation.h"

#include "ascolto/json.h"

#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

#define ASCOLTO_TRANSLATION_TIMEOUT_MS 15000
#define ASCOLTO_TRANSLATION_LINE_CAP 8192

struct ascolto_translation {
    pthread_mutex_t mutex;
    char helper[1024];
    pid_t pid;
    int input_fd;
    int output_fd;
    uint64_t next_id;
    char read_buf[ASCOLTO_TRANSLATION_LINE_CAP];
    size_t read_len;
};

static void set_error(char *error, size_t cap, const char *message) {
    if (!error || cap == 0) return;
    snprintf(error, cap, "%s", message ? message : "");
}

static int write_all(int fd, const char *data, size_t length) {
    while (length > 0) {
        ssize_t written = write(fd, data, length);
        if (written < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        data += written;
        length -= (size_t)written;
    }
    return 0;
}

static int remaining_ms(const struct timespec *deadline) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    int64_t ms = (int64_t)(deadline->tv_sec - now.tv_sec) * 1000 +
                 (int64_t)(deadline->tv_nsec - now.tv_nsec) / 1000000;
    return ms > 0 ? (int)ms : 0;
}

static void reset_process(ascolto_translation_t *translation) {
    if (translation->input_fd >= 0) close(translation->input_fd);
    if (translation->output_fd >= 0) close(translation->output_fd);
    translation->input_fd = -1;
    translation->output_fd = -1;
    translation->pid = 0;
    translation->read_len = 0;
}

static void stop_process(ascolto_translation_t *translation) {
    if (translation->pid > 0) {
        if (translation->input_fd >= 0) close(translation->input_fd);
        translation->input_fd = -1;
        kill(translation->pid, SIGTERM);
        int status = 0;
        for (int i = 0; i < 20; i++) {
            pid_t waited = waitpid(translation->pid, &status, WNOHANG);
            if (waited == translation->pid) break;
            struct timespec delay = {.tv_sec = 0, .tv_nsec = 50000000};
            nanosleep(&delay, NULL);
        }
        if (waitpid(translation->pid, &status, WNOHANG) == 0) {
            kill(translation->pid, SIGKILL);
            while (waitpid(translation->pid, &status, 0) < 0 && errno == EINTR) {}
        }
    }
    reset_process(translation);
}

static int start_process(ascolto_translation_t *translation, char *error, size_t error_cap) {
    if (translation->pid > 0) return 0;
    if (access(translation->helper, X_OK) != 0) {
        set_error(error, error_cap, "helper_missing");
        return ASCOLTO_TRANSLATION_TRANSPORT;
    }

    int input_pipe[2] = {-1, -1};
    int output_pipe[2] = {-1, -1};
    if (pipe(input_pipe) != 0 || pipe(output_pipe) != 0) {
        if (input_pipe[0] >= 0) { close(input_pipe[0]); close(input_pipe[1]); }
        if (output_pipe[0] >= 0) { close(output_pipe[0]); close(output_pipe[1]); }
        set_error(error, error_cap, "pipe_failed");
        return ASCOLTO_TRANSLATION_TRANSPORT;
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, input_pipe[0], STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&actions, output_pipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT);
    char *arguments[] = {translation->helper, NULL};
    pid_t pid = 0;
    int result = posix_spawn(&pid, translation->helper, &actions, &attributes, arguments, environ);
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    close(input_pipe[0]);
    close(output_pipe[1]);
    if (result != 0) {
        close(input_pipe[1]);
        close(output_pipe[0]);
        set_error(error, error_cap, "spawn_failed");
        return ASCOLTO_TRANSLATION_TRANSPORT;
    }

    translation->pid = pid;
    translation->input_fd = input_pipe[1];
    translation->output_fd = output_pipe[0];
    translation->next_id = 1;
    translation->read_len = 0;
    return 0;
}

static int read_line_locked(ascolto_translation_t *translation, char *line, size_t cap) {
    struct timespec deadline;
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += ASCOLTO_TRANSLATION_TIMEOUT_MS / 1000;
    deadline.tv_nsec += (long)(ASCOLTO_TRANSLATION_TIMEOUT_MS % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec += 1;
        deadline.tv_nsec -= 1000000000L;
    }

    for (;;) {
        char *newline = memchr(translation->read_buf, '\n', translation->read_len);
        if (newline) {
            size_t length = (size_t)(newline - translation->read_buf);
            if (length + 1 > cap) return ASCOLTO_TRANSLATION_INVALID;
            memcpy(line, translation->read_buf, length);
            line[length] = '\0';
            size_t consumed = length + 1;
            memmove(translation->read_buf, translation->read_buf + consumed,
                    translation->read_len - consumed);
            translation->read_len -= consumed;
            return ASCOLTO_TRANSLATION_OK;
        }
        if (translation->read_len == sizeof(translation->read_buf))
            return ASCOLTO_TRANSLATION_INVALID;

        int timeout = remaining_ms(&deadline);
        if (timeout <= 0) return ASCOLTO_TRANSLATION_TIMEOUT;
        struct pollfd poll_fd = {.fd = translation->output_fd, .events = POLLIN};
        int ready = poll(&poll_fd, 1, timeout);
        if (ready < 0) {
            if (errno == EINTR) continue;
            return ASCOLTO_TRANSLATION_TRANSPORT;
        }
        if (ready == 0) return ASCOLTO_TRANSLATION_TIMEOUT;
        if (poll_fd.revents & (POLLERR | POLLHUP | POLLNVAL))
            return ASCOLTO_TRANSLATION_TRANSPORT;

        ssize_t got = read(translation->output_fd,
                           translation->read_buf + translation->read_len,
                           sizeof(translation->read_buf) - translation->read_len);
        if (got > 0) {
            translation->read_len += (size_t)got;
            continue;
        }
        if (got == 0) return ASCOLTO_TRANSLATION_TRANSPORT;
        if (errno != EINTR && errno != EAGAIN) return ASCOLTO_TRANSLATION_TRANSPORT;
    }
}

static const char *json_value(const char *json, const char *key) {
    char pattern[64];
    snprintf(pattern, sizeof(pattern), "\"%s\":", key);
    const char *found = strstr(json, pattern);
    if (!found) return NULL;
    found += strlen(pattern);
    while (*found == ' ' || *found == '\t') found++;
    return found;
}

static int append_utf8(char *out, size_t cap, size_t *length, uint32_t codepoint) {
    if (codepoint <= 0x7f) {
        if (*length + 1 >= cap) return -1;
        out[(*length)++] = (char)codepoint;
    } else if (codepoint <= 0x7ff) {
        if (*length + 2 >= cap) return -1;
        out[(*length)++] = (char)(0xc0 | (codepoint >> 6));
        out[(*length)++] = (char)(0x80 | (codepoint & 0x3f));
    } else if (codepoint <= 0xffff) {
        if (*length + 3 >= cap) return -1;
        out[(*length)++] = (char)(0xe0 | (codepoint >> 12));
        out[(*length)++] = (char)(0x80 | ((codepoint >> 6) & 0x3f));
        out[(*length)++] = (char)(0x80 | (codepoint & 0x3f));
    } else {
        if (*length + 4 >= cap) return -1;
        out[(*length)++] = (char)(0xf0 | (codepoint >> 18));
        out[(*length)++] = (char)(0x80 | ((codepoint >> 12) & 0x3f));
        out[(*length)++] = (char)(0x80 | ((codepoint >> 6) & 0x3f));
        out[(*length)++] = (char)(0x80 | (codepoint & 0x3f));
    }
    return 0;
}

static int hex_value(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int extract_string(const char *json, const char *key, char *out, size_t cap) {
    const char *value = json_value(json, key);
    if (!value || *value != '"') return -1;
    value++;
    size_t length = 0;
    while (*value && *value != '"') {
        unsigned char c = (unsigned char)*value++;
        if (c == '\\') {
            char escape = *value++;
            switch (escape) {
                case '"': c = '"'; break;
                case '\\': c = '\\'; break;
                case '/': c = '/'; break;
                case 'b': c = '\b'; break;
                case 'f': c = '\f'; break;
                case 'n': c = '\n'; break;
                case 'r': c = '\r'; break;
                case 't': c = '\t'; break;
                case 'u': {
                    if (!value[0] || !value[1] || !value[2] || !value[3]) return -1;
                    uint32_t codepoint = 0;
                    for (int i = 0; i < 4; i++) {
                        int digit = hex_value(value[i]);
                        if (digit < 0) return -1;
                        codepoint = (codepoint << 4) | (uint32_t)digit;
                    }
                    value += 4;
                    if (codepoint >= 0xd800 && codepoint <= 0xdbff &&
                        value[0] == '\\' && value[1] == 'u') {
                        uint32_t low = 0;
                        for (int i = 0; i < 4; i++) {
                            int digit = hex_value(value[2 + i]);
                            if (digit < 0) return -1;
                            low = (low << 4) | (uint32_t)digit;
                        }
                        if (low >= 0xdc00 && low <= 0xdfff) {
                            codepoint = 0x10000 + ((codepoint - 0xd800) << 10) + (low - 0xdc00);
                            value += 6;
                        }
                    }
                    if (append_utf8(out, cap, &length, codepoint)) return -1;
                    continue;
                }
                default: return -1;
            }
        }
        if (length + 1 >= cap) return -1;
        out[length++] = (char)c;
    }
    if (*value != '"') return -1;
    out[length] = '\0';
    return 0;
}

static int extract_bool(const char *json, const char *key, bool *out) {
    const char *value = json_value(json, key);
    if (!value) return -1;
    if (strncmp(value, "true", 4) == 0) { *out = true; return 0; }
    if (strncmp(value, "false", 5) == 0) { *out = false; return 0; }
    return -1;
}

static int extract_id(const char *json, uint64_t *out) {
    const char *value = json_value(json, "id");
    if (!value) return -1;
    char *end = NULL;
    unsigned long long id = strtoull(value, &end, 10);
    if (end == value) return -1;
    *out = (uint64_t)id;
    return 0;
}

static int send_request(ascolto_translation_t *translation, const char *op,
                        const char *text, const char *source, const char *target,
                        uint64_t id, char *error, size_t error_cap) {
    char *request = NULL;
    size_t request_length = 0;
    FILE *stream = open_memstream(&request, &request_length);
    if (!stream) {
        set_error(error, error_cap, "request_alloc_failed");
        return ASCOLTO_TRANSLATION_TRANSPORT;
    }
    fprintf(stream, "{\"id\":%llu", (unsigned long long)id);
    if (op) {
        fprintf(stream, ",\"op\":");
        ascolto_write_json_string(stream, op);
    }
    if (text) {
        fprintf(stream, ",\"text\":");
        ascolto_write_json_string(stream, text);
    }
    fprintf(stream, ",\"source\":");
    ascolto_write_json_string(stream, source);
    fprintf(stream, ",\"target\":");
    ascolto_write_json_string(stream, target);
    fprintf(stream, "}\n");
    if (fclose(stream) != 0) {
        free(request);
        set_error(error, error_cap, "request_alloc_failed");
        return ASCOLTO_TRANSLATION_TRANSPORT;
    }

    int result = write_all(translation->input_fd, request, request_length);
    free(request);
    if (result != 0) {
        set_error(error, error_cap, "write_failed");
        return ASCOLTO_TRANSLATION_TRANSPORT;
    }
    return ASCOLTO_TRANSLATION_OK;
}

static int response_error(const char *line, char *error, size_t error_cap) {
    char code[128] = "";
    if (extract_string(line, "error", code, sizeof(code))) {
        set_error(error, error_cap, "invalid_response");
        return ASCOLTO_TRANSLATION_INVALID;
    }
    set_error(error, error_cap, code);
    if (strcmp(code, "not_installed") == 0) return ASCOLTO_TRANSLATION_NOT_INSTALLED;
    if (strcmp(code, "unsupported_pair") == 0 || strcmp(code, "same_language") == 0)
        return ASCOLTO_TRANSLATION_UNSUPPORTED;
    if (strcmp(code, "cancelled") == 0) return ASCOLTO_TRANSLATION_TIMEOUT;
    return ASCOLTO_TRANSLATION_FAILED;
}

static int perform_request(ascolto_translation_t *translation, const char *op,
                           const char *text, const char *source, const char *target,
                           char *out, size_t out_cap, char *error, size_t error_cap) {
    int result = start_process(translation, error, error_cap);
    if (result != ASCOLTO_TRANSLATION_OK) return result;

    uint64_t id = translation->next_id++;
    result = send_request(translation, op, text, source, target, id, error, error_cap);
    if (result != ASCOLTO_TRANSLATION_OK) {
        stop_process(translation);
        return result;
    }

    char line[ASCOLTO_TRANSLATION_LINE_CAP];
    result = read_line_locked(translation, line, sizeof(line));
    if (result != ASCOLTO_TRANSLATION_OK) {
        set_error(error, error_cap, result == ASCOLTO_TRANSLATION_TIMEOUT ? "timeout" : "helper_exited");
        stop_process(translation);
        return result;
    }

    uint64_t response_id = 0;
    if (extract_id(line, &response_id) || response_id != id) {
        set_error(error, error_cap, "invalid_response");
        stop_process(translation);
        return ASCOLTO_TRANSLATION_INVALID;
    }
    bool ok = false;
    if (extract_bool(line, "ok", &ok)) {
        set_error(error, error_cap, "invalid_response");
        stop_process(translation);
        return ASCOLTO_TRANSLATION_INVALID;
    }
    if (!ok) {
        result = response_error(line, error, error_cap);
        return result;
    }

    if (op && strcmp(op, "status") == 0) {
        if (extract_string(line, "status", out, out_cap)) {
            set_error(error, error_cap, "invalid_response");
            return ASCOLTO_TRANSLATION_INVALID;
        }
    } else if (extract_string(line, "text", out, out_cap)) {
        set_error(error, error_cap, "invalid_response");
        return ASCOLTO_TRANSLATION_INVALID;
    }
    return ASCOLTO_TRANSLATION_OK;
}

ascolto_translation_t *ascolto_translation_create(const char *helper_path) {
    if (!helper_path || !helper_path[0]) return NULL;
    ascolto_translation_t *translation = calloc(1, sizeof(*translation));
    if (!translation) return NULL;
    pthread_mutex_init(&translation->mutex, NULL);
    snprintf(translation->helper, sizeof(translation->helper), "%s", helper_path);
    translation->pid = 0;
    translation->input_fd = -1;
    translation->output_fd = -1;
    return translation;
}

void ascolto_translation_destroy(ascolto_translation_t *translation) {
    if (!translation) return;
    pthread_mutex_lock(&translation->mutex);
    stop_process(translation);
    pthread_mutex_unlock(&translation->mutex);
    pthread_mutex_destroy(&translation->mutex);
    free(translation);
}

int ascolto_translation_translate(ascolto_translation_t *translation,
                                  const char *text, const char *source,
                                  const char *target, char *out, size_t out_cap,
                                  char *error, size_t error_cap) {
    if (!translation || !text || !source || !target || !out || out_cap == 0)
        return ASCOLTO_TRANSLATION_INVALID;
    out[0] = '\0';
    pthread_mutex_lock(&translation->mutex);
    int result = perform_request(translation, NULL, text, source, target,
                                 out, out_cap, error, error_cap);
    pthread_mutex_unlock(&translation->mutex);
    return result;
}

int ascolto_translation_status(ascolto_translation_t *translation,
                               const char *source, const char *target,
                               char *out, size_t out_cap) {
    if (!translation || !source || !target || !out || out_cap == 0)
        return ASCOLTO_TRANSLATION_INVALID;
    out[0] = '\0';
    pthread_mutex_lock(&translation->mutex);
    int result = perform_request(translation, "status", NULL, source, target,
                                 out, out_cap, NULL, 0);
    pthread_mutex_unlock(&translation->mutex);
    return result;
}

int ascolto_translation_default_helper(char *out, size_t out_cap) {
    if (!out || out_cap == 0) return -1;
    char executable[1024];
    uint32_t size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &size) != 0) return -1;
    char *slash = strrchr(executable, '/');
    if (!slash) return -1;
    *slash = '\0';

    char candidate[1024];
    char *macos = strrchr(executable, '/');
    if (macos && strcmp(macos + 1, "MacOS") == 0) {
        *macos = '\0';
        snprintf(candidate, sizeof(candidate), "%s/Resources/ascolto-translate", executable);
    } else {
        snprintf(candidate, sizeof(candidate), "%s/ascolto-translate", executable);
    }
    if (access(candidate, X_OK) != 0) {
        snprintf(candidate, sizeof(candidate), "%s/../Resources/ascolto-translate", executable);
    }
    if (access(candidate, X_OK) != 0) return -1;
    snprintf(out, out_cap, "%s", candidate);
    return 0;
}
