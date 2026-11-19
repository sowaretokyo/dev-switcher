#include <sys/file.h>
#include <sys/stat.h>
#include <poll.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* アプリとは別セッションで生存し、EOFまで回収する。起動するコマンドは持たない。 */
typedef struct {
    int directory, lock, error;
    char name[NAME_MAX + 1], previous[NAME_MAX + 1];
} Log;

static int write_all(int fd, const void *data, size_t size) {
    const char *p = data;
    while (size) {
        ssize_t n = write(fd, p, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n; size -= (size_t)n;
    }
    return 0;
}

static int lock_log(int fd) {
    int result;
    do { result = flock(fd, LOCK_EX); } while (result < 0 && errno == EINTR);
    return result;
}

static int private_file(int directory, const char *name) {
    int fd = openat(directory, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    struct stat s;
    if (fstat(fd, &s) || !S_ISREG(s.st_mode) || s.st_uid != geteuid() || s.st_nlink != 1 || fchmod(fd, 0600)) {
        close(fd); errno = EPERM; return -1;
    }
    return fd;
}

static int remove_previous(Log *log) {
    struct stat s;
    if (fstatat(log->directory, log->previous, &s, AT_SYMLINK_NOFOLLOW)) return errno == ENOENT ? 0 : -1;
    if (!S_ISREG(s.st_mode) || s.st_uid != geteuid() || s.st_nlink != 1) { errno = EPERM; return -1; }
    return unlinkat(log->directory, log->previous, 0);
}

static int keep_tail(int fd, off_t size, off_t limit) {
    char buffer[16384];
    off_t read_offset = size - limit, write_offset = 0;
    while (read_offset < size) {
        size_t count = (size_t)(size - read_offset);
        if (count > sizeof(buffer)) count = sizeof(buffer);
        ssize_t n = pread(fd, buffer, count, read_offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0 || lseek(fd, write_offset, SEEK_SET) < 0 || write_all(fd, buffer, (size_t)n)) return -1;
        read_offset += n; write_offset += n;
    }
    return ftruncate(fd, limit);
}

static int open_log(Log *log, const char *path, int append, off_t limit) {
    char parent[PATH_MAX], lockname[NAME_MAX + 1], errorname[NAME_MAX + 1];
    const char *slash = strrchr(path, '/');
    if (!slash || slash == path || strlen(path) >= sizeof(parent) || strlen(slash + 1) > NAME_MAX - 6) { errno = EINVAL; return -1; }
    size_t length = (size_t)(slash - path);
    memcpy(parent, path, length); parent[length] = '\0';
    strcpy(log->name, slash + 1);
    snprintf(log->previous, sizeof(log->previous), "%s.1", log->name);
    snprintf(lockname, sizeof(lockname), "%s.lock", log->name);
    snprintf(errorname, sizeof(errorname), "%s.error", log->name);
    log->directory = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (log->directory < 0) return -1;
    struct stat directory;
    if (fstat(log->directory, &directory) || directory.st_uid != geteuid() || fchmod(log->directory, 0700)) return -1;
    log->lock = private_file(log->directory, lockname);
    if (log->lock < 0 || lock_log(log->lock)) return -1;
    log->error = private_file(log->directory, errorname);
    int fd = private_file(log->directory, log->name);
    int result = -1;
    if (fd >= 0 && log->error >= 0) {
        struct stat s;
        if (!fstat(fd, &s)) {
            /* 新規セッションだけを初期化する。旧版の巨大ログは末尾だけを保持する。 */
            if (!append) {
                if (!ftruncate(fd, 0) && !remove_previous(log) && !ftruncate(log->error, 0)) result = 0;
            } else if (s.st_size <= limit) {
                result = 0;
            } else {
                if (!keep_tail(fd, s.st_size, limit) && !remove_previous(log)) result = 0;
            }
        }
    }
    if (fd >= 0) close(fd);
    flock(log->lock, LOCK_UN);
    return result;
}

static int append_log(Log *log, const char *data, size_t size, off_t limit) {
    if (lock_log(log->lock)) return -1;
    int fd = private_file(log->directory, log->name), result = -1;
    if (fd < 0) goto done;
    while (size) {
        struct stat s;
        if (fstat(fd, &s)) goto done;
        if (s.st_size >= limit) {
            if (remove_previous(log) || renameat(log->directory, log->name, log->directory, log->previous)) goto done;
            close(fd);
            fd = private_file(log->directory, log->name);
            if (fd < 0) goto done;
            s.st_size = 0;
        }
        size_t count = (size_t)(limit - s.st_size);
        if (count > size) count = size;
        if (lseek(fd, 0, SEEK_END) < 0 || write_all(fd, data, count)) goto done;
        data += count; size -= count;
    }
    result = 0;
done:
    if (fd >= 0) close(fd);
    flock(log->lock, LOCK_UN);
    return result;
}

int main(int argc, char **argv) {
    /* fd 3/4: stdout/stderrの読み手、fd 5: 起動確認。PATHやシェルは使わない。 */
    int32_t status = EINVAL;
    if (argc != 5 || (strcmp(argv[3], "append") && strcmp(argv[3], "reset"))) {
        write_all(5, &status, sizeof(status)); return 1;
    }
    char *end;
    long long bytes = strtoll(argv[4], &end, 10);
    if (*end || bytes <= 0 || bytes > 10 * 1024 * 1024 || !strcmp(argv[1], argv[2])) {
        write_all(5, &status, sizeof(status)); return 1;
    }
    Log logs[2] = {0};
    for (int i = 0; i < 2; i++) {
        if (open_log(&logs[i], argv[i + 1], !strcmp(argv[3], "append"), (off_t)bytes)) {
            status = errno ? errno : EIO;
            write_all(5, &status, sizeof(status)); return 1;
        }
    }
    status = 0;
    if (write_all(5, &status, sizeof(status))) return 1;
    close(5);
    struct pollfd inputs[2] = {{3, POLLIN, 0}, {4, POLLIN, 0}};
    char buffer[16384];
    int remaining = 2;
    while (remaining) {
        if (poll(inputs, 2, -1) < 0) { if (errno == EINTR) continue; return 1; }
        for (int i = 0; i < 2; i++) {
            if (inputs[i].fd < 0 || !inputs[i].revents) continue;
            ssize_t count = read(inputs[i].fd, buffer, sizeof(buffer));
            if (count < 0 && errno == EINTR) continue;
            if (count == 0) { close(inputs[i].fd); inputs[i].fd = -1; remaining--; continue; }
            if (count < 0 || append_log(&logs[i], buffer, (size_t)count, (off_t)bytes)) {
                /* 障害を状態ファイルへ残して終了する。出力の無言破棄はしない。 */
                const char message[] = "Log collector failed to read or persist output.\n";
                ftruncate(logs[i].error, 0);
                pwrite(logs[i].error, message, sizeof(message) - 1, 0);
                return 1;
            }
        }
    }
    return 0;
}
