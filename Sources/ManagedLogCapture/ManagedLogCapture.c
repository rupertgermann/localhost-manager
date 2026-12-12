// launchd owns this process and its command in one process group, independently of the app.
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "ManagedLogCapture.h"

extern char **environ;

enum { chunk_size = 64 * 1024, capture_error = 125 };

struct stream {
    int pipe[2];
    int file;
};

static int write_at(int fd, const char *data, size_t count, off_t offset) {
    while (count > 0) {
        ssize_t written = pwrite(fd, data, count, offset);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) return -1;
        data += written;
        count -= written;
        offset += written;
    }
    return 0;
}

// Compact in place in batches. The file remains plain chronological bytes and never exceeds limit.
static void append(int fd, const char *data, size_t count, off_t limit) {
    struct stat info;
    if (fstat(fd, &info) < 0) return;
    off_t size = info.st_size;
    if (count > (size_t)limit) {
        data += count - limit;
        count = (size_t)limit;
    }
    if (size > limit - (off_t)count) {
        off_t keep = limit / 2;
        if (keep > limit - (off_t)count) keep = limit - (off_t)count;
        if (keep > size) keep = size;
        char buffer[chunk_size];
        for (off_t copied = 0; copied < keep;) {
            size_t length = keep - copied < chunk_size ? (size_t)(keep - copied) : chunk_size;
            ssize_t n = pread(fd, buffer, length, size - keep + copied);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0 || write_at(fd, buffer, (size_t)n, copied) < 0) return;
            copied += n;
        }
        if (ftruncate(fd, keep) < 0) return;
        size = keep;
    }
    // A full disk must not block or kill the service. Retry capture on the next chunk.
    write_at(fd, data, count, size);
}

static ssize_t drain(struct stream *stream, size_t count, off_t limit) {
    char buffer[chunk_size];
    ssize_t n;
    do {
        n = read(stream->pipe[0], buffer, count < sizeof(buffer) ? count : sizeof(buffer));
    } while (n < 0 && errno == EINTR);
    if (n > 0) append(stream->file, buffer, (size_t)n, limit);
    else {
        close(stream->pipe[0]);
        stream->pipe[0] = -1;
    }
    return n;
}

static void handle_term(int signo) { (void)signo; } // Handled on the kqueue, alongside pipe reads.

int capture_managed_command(const char *capacity, const char *command, const char *run_folder) {
    char *end;
    long limit = strtol(capacity, &end, 10);
    if (*end || limit < 1 || limit > INT_MAX) return capture_error;

    int folder = open(run_folder, O_DIRECTORY | O_NOFOLLOW_ANY | O_RDONLY);
    if (folder < 0) return capture_error;
    const char *separator = strrchr(run_folder, '/');
    if (separator == NULL || separator[1] == '\0') return capture_error;
    const char *run = separator + 1;
    struct stream streams[2];
    struct kevent changes[4];
    int queue = kqueue();
    if (queue < 0) return capture_error;
    for (int i = 0; i < 2; i++) {
        const char *name = i == 0 ? MANAGED_STDOUT_LOG : MANAGED_STDERR_LOG;
        streams[i].file = openat(folder, name, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
        if (streams[i].file < 0 ||
            fsetxattr(streams[i].file, MANAGED_CAPTURE_MARKER, run, strlen(run), 0, XATTR_CREATE) < 0 ||
            pipe(streams[i].pipe) < 0) return capture_error;
        EV_SET(&changes[i], streams[i].pipe[0], EVFILT_READ, EV_ADD, 0, 0, &streams[i]);
    }
    close(folder);
    signal(SIGCHLD, SIG_DFL);
    EV_SET(&changes[2], SIGTERM, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    EV_SET(&changes[3], SIGCHLD, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    if (kevent(queue, changes, 4, NULL, 0, NULL) < 0) return capture_error;
    if (signal(SIGTERM, handle_term) == SIG_ERR) return capture_error;

    // Inherit launchd's process group; stopping the job must also clean up the shell's children.
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) return capture_error;
    for (int i = 0; i < 2; i++) {
        if (posix_spawn_file_actions_addclose(&actions, streams[i].pipe[0]) ||
            posix_spawn_file_actions_adddup2(&actions, streams[i].pipe[1], STDOUT_FILENO + i) ||
            posix_spawn_file_actions_addclose(&actions, streams[i].pipe[1])) return capture_error;
    }
    pid_t child;
    char *args[] = { "/bin/sh", "-c", (char *)command, NULL };
    int error = posix_spawn(&child, "/bin/sh", &actions, NULL, args, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (error != 0) return capture_error;
    for (int i = 0; i < 2; i++) close(streams[i].pipe[1]);

    int status;
    for (;;) {
        pid_t finished = waitpid(child, &status, WNOHANG);
        if (finished == child) break;
        if (finished < 0 && errno != EINTR) return capture_error;
        struct kevent events[4];
        int n = kevent(queue, NULL, 0, events, 4, NULL);
        if (n < 0 && errno != EINTR) return capture_error;
        for (int i = 0; i < n; i++) {
            if (events[i].filter == EVFILT_READ) drain(events[i].udata, chunk_size, limit);
            if (events[i].filter == EVFILT_SIGNAL && events[i].ident == SIGTERM) kill(child, SIGTERM);
        }
    }

    // Drain every byte the command left in the pipes. Background descendants may still hold
    // them open; waiting for EOF would prevent launchd from cleaning up their process group.
    for (int i = 0; i < 2; i++) {
        int pending = 0;
        if (streams[i].pipe[0] < 0 || ioctl(streams[i].pipe[0], FIONREAD, &pending) < 0) continue;
        while (pending > 0) {
            ssize_t n = drain(&streams[i], (size_t)pending, limit);
            if (n <= 0) break;
            pending -= (int)n;
        }
    }
    if (WIFSIGNALED(status)) {
        int sig = WTERMSIG(status);
        signal(sig, SIG_DFL);
        raise(sig);
        return 128 + sig;
    }
    return WEXITSTATUS(status);
}
