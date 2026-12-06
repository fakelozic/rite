#define _GNU_SOURCE
#include "bench.h"
#include <dirent.h>
#include <linux/fs.h>
#include <linux/openat2.h>
#include <stddef.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/sendfile.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#ifndef NO_RING
#include "ring.h"
#endif

#define INFO_MASK (STATX_TYPE | STATX_MODE | STATX_SIZE | STATX_MTIME | STATX_INO | STATX_NLINK)
static unsigned long long calls;
static int eq(const char *a, const char *b) { return strcmp(a, b) == 0; }

static void fill(char *buf, size_t n) {
    uint32_t seed = 4242;
    for (size_t i = 0; i < n; i++) {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        buf[i] = i % 80 == 79 ? '\n' : ' ' + seed % 95;
    }
}
static void fixture(const char *path, size_t bytes) {
    char *buf = allocate(bytes);
    fill(buf, bytes);
    int fd = checked(open(path, O_WRONLY | O_CREAT | O_EXCL, 0600), "fixture");
    write_all(fd, buf, bytes);
    checked(fsync(fd), "fixture sync");
    checked(close(fd), "fixture close");
    free(buf);
}
static void make_entries(const char *path, long count, int tree, size_t bytes) {
    checked(mkdir(path, 0700), "mkdir");
    int root = checked(open(path, O_RDONLY | O_DIRECTORY), "open root");
    char *buf = allocate(bytes);
    fill(buf, bytes);
    int dir = root;
    for (long i = 0; i < count; i++) {
        char name[32];
        if (tree && i % 1000 == 0) {
            if (dir != root) checked(close(dir), "close dir");
            snprintf(name, sizeof(name), "d%06ld", i / 1000);
            checked(mkdirat(root, name, 0700), "mkdirat");
            dir = checked(openat(root, name, O_RDONLY | O_DIRECTORY), "openat dir");
        }
        snprintf(name, sizeof(name), "f%07ld", i);
        int fd = checked(openat(dir, name, O_WRONLY | O_CREAT | O_EXCL, 0600), "openat entry");
        write_all(fd, buf, bytes);
        checked(close(fd), "close entry");
    }
    if (dir != root) checked(close(dir), "close dir");
    checked(close(root), "close root");
    free(buf);
}
static long long save(const char *dir, const char *method, const char *sync,
                      size_t bytes, int count, int distinct) {
    char *buf = allocate(bytes);
    fill(buf, bytes);
    int dfd = checked(open(dir, O_RDONLY | O_DIRECTORY), "dir");
    int plain = eq(method, "plain");
    int direct_link = eq(method, "tmpfile-empty-path");
    int unnamed = direct_link || eq(method, "tmpfile") || eq(method, "link-new");
    int file_data = eq(sync, "data") || eq(sync, "data+dir") || eq(sync, "batch");
    int file_sync = eq(sync, "file") || eq(sync, "both");
    int dir_sync = eq(sync, "dir") || eq(sync, "both") || eq(sync, "data+dir");
    int replacement = !eq(method, "link-new") && !eq(method, "noreplace") && !distinct;
    if (replacement) {
        int old = checked(openat(dfd, "dst", O_WRONLY | O_CREAT | O_EXCL, 0600), "existing dst");
        write_all(old, "old", 3);
        checked(fsync(old), "sync old");
        checked(close(old), "close old");
        checked(fsync(dfd), "sync existing name");
    }
    long long start = ns();
    for (int i = 0; i < count; i++) {
        char target[32] = "dst";
        if (!replacement) snprintf(target, sizeof(target), "dst%07d", i);
        const char *temp = ".stage";
        int fd;
        if (unnamed) {
            fd = checked(openat(dfd, ".", O_TMPFILE | O_WRONLY | O_CLOEXEC, 0600), "O_TMPFILE");
        } else if (plain) {
            fd = checked(openat(dfd, target, O_TRUNC | O_CREAT | O_WRONLY | O_CLOEXEC, 0600), "truncate");
        } else {
            fd = checked(openat(dfd, temp, O_EXCL | O_CREAT | O_WRONLY | O_CLOEXEC, 0600), "create stage");
        }
        write_all(fd, buf, bytes);
        if (file_data) checked(fdatasync(fd), "fdatasync");
        if (file_sync) checked(fsync(fd), "file fsync");
        if (unnamed) {
            char proc[64];
            snprintf(proc, sizeof(proc), "/proc/self/fd/%d", fd);
            if (direct_link) checked(linkat(fd, "", dfd, temp, AT_EMPTY_PATH), "linkat AT_EMPTY_PATH");
            else checked(linkat(AT_FDCWD, proc, dfd, eq(method, "link-new") ? target : temp, AT_SYMLINK_FOLLOW), "linkat");
        }
        checked(close(fd), "close file");
        if (!plain && !eq(method, "link-new")) {
            unsigned flags = eq(method, "exchange") ? RENAME_EXCHANGE : eq(method, "noreplace") ? RENAME_NOREPLACE : 0;
            if (flags) checked(syscall(SYS_renameat2, dfd, temp, dfd, target, flags), "renameat2");
            else checked(renameat(dfd, temp, dfd, target), "renameat");
            if (flags == RENAME_EXCHANGE) checked(unlinkat(dfd, temp, 0), "unlink old name");
        }
        if (dir_sync) checked(fsync(dfd), "dir fsync");
    }
    if (eq(sync, "batch")) checked(fsync(dfd), "batch dir fsync");
    long long elapsed = ns() - start;
    for (int i = 0; i < (replacement ? 1 : count); i++) {
        char target[32] = "dst";
        if (!replacement) snprintf(target, sizeof(target), "dst%07d", i);
        struct stat st;
        checked(fstatat(dfd, target, &st, 0), "verify save");
        require((size_t)st.st_size == bytes, "saved size mismatch");
        checked(unlinkat(dfd, target, 0), "unlink save");
    }
    checked(close(dfd), "close dir");
    free(buf);
    return elapsed;
}
static size_t size_of(int fd) {
    struct statx st;
    checked(statx(fd, "", AT_EMPTY_PATH, STATX_SIZE, &st), "statx size");
    require(st.stx_mask & STATX_SIZE, "missing size");
    return st.stx_size;
}
static unsigned long long touch(const unsigned char *p, size_t size) {
    unsigned long long sum = 0;
    for (size_t i = 0; i < size; i += 4096) sum += p[i];
    if (size) sum += p[size - 1];
    return sum;
}
static unsigned long long full_scan(const unsigned char *p, size_t size) {
    unsigned long long sum = 0;
    for (size_t i = 0; i < size; i++) sum += p[i];
    return sum;
}
static unsigned long long read_file(const char *path, const char *method, size_t chunk, size_t expected) {
    int fd = checked(open(path, O_RDONLY | O_CLOEXEC), "open read");
    size_t used = 0;
    unsigned long long sum = 0;
    if (eq(method, "mmap") || eq(method, "mmap-scan")) {
        used = size_of(fd);
        unsigned char *p = mmap(NULL, used, PROT_READ, MAP_PRIVATE, fd, 0);
        if (p == MAP_FAILED) fail("mmap file");
        sum = eq(method, "mmap-scan") ? full_scan(p, used) : touch(p, used);
        checked(munmap(p, used), "munmap");
    } else if (eq(method, "lines")) {
        char *buf = allocate(chunk);
        size_t n;
        unsigned long long lines = 0;
        char last = 0;
        while ((n = read_once(fd, buf, chunk)) != 0) {
            char *p = buf, *end = buf + n;
            while ((p = memchr(p, '\n', end - p))) {
                lines++;
                p++;
            }
            used += n;
            last = end[-1];
        }
        free(buf);
        require(lines == expected / 80, "line count mismatch");
        sum = lines + (used && last != '\n');
    } else {
        int sized = eq(method, "sized") || eq(method, "sized-scan");
        size_t capacity = sized ? size_of(fd) : chunk;
        unsigned char *p = allocate(capacity);
        for (;;) {
            if (used == capacity) {
                if (sized) {
                    unsigned char next;
                    if (!read_once(fd, &next, 1)) break;
                    size_t new_capacity = capacity + 16384;
                    unsigned char *grown = realloc(p, new_capacity);
                    if (!grown) fail("realloc");
                    p = grown;
                    capacity = new_capacity;
                    p[used++] = next;
                } else {
                    capacity += capacity / 2;
                    unsigned char *grown = realloc(p, capacity);
                    if (!grown) fail("realloc");
                    p = grown;
                }
            }
            size_t request = capacity - used;
            if (!sized && request > chunk) request = chunk;
            ssize_t n = read_once(fd, p + used, request);
            if (!n) break;
            used += n;
        }
        sum = eq(method, "sized-scan") ? full_scan(p, used) : touch(p, used);
        free(p);
    }
    require(used == expected, "read size mismatch");
    checked(close(fd), "close input");
    return sum;
}
static long long copy_file(const char *from, const char *to, const char *method, int durable, size_t expected) {
    long long start = ns();
    int in = checked(open(from, O_RDONLY | O_CLOEXEC), "copy source");
    int out = checked(open(to, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600), "copy destination");
    size_t bytes = 0;
    if (eq(method, "clone")) {
        checked(ioctl(out, FICLONE, in), "FICLONE");
        bytes = size_of(out);
    } else {
        char buf[65536];
        ssize_t n;
        for (;;) {
            if (eq(method, "range")) n = copy_file_range(in, NULL, out, NULL, 1 << 30, 0);
            else if (eq(method, "sendfile")) n = sendfile(out, in, NULL, 1 << 30);
            else {
                n = read_once(in, buf, sizeof(buf));
                write_all(out, buf, n);
            }
            if (n < 0 && errno == EINTR) continue;
            if (n < 0) fail("copy");
            if (!n) break;
            bytes += n;
        }
    }
    if (durable) checked(fsync(out), "copy file fsync");
    checked(close(out), "close copy");
    checked(close(in), "close source");
    if (durable) {
        checked(rename(to, "copy-published"), "publish copy");
        int dir = checked(open(".", O_RDONLY | O_DIRECTORY), "copy directory");
        checked(fsync(dir), "copy directory fsync");
        checked(close(dir), "close copy directory");
        to = "copy-published";
    }
    long long elapsed = ns() - start;
    require(bytes == expected, "copied bytes mismatch");
    struct stat tr;
    checked(stat(to, &tr), "verify copy size");
    require((size_t)tr.st_size == expected, "copy file size mismatch");
    checked(unlink(to), "unlink copy");
    return elapsed;
}
struct dents {
    uint64_t inode;
    int64_t offset;
    unsigned short length;
    unsigned char type;
    char name[];
};
static unsigned long long directory(int fd, size_t block, int walk, unsigned mask) {
    char *buf = allocate(block);
    unsigned long long entries = 0;
    for (;;) {
        int n = checked(syscall(SYS_getdents64, fd, buf, block), "getdents64");
        calls++;
        if (!n) break;
        for (int i = 0; i < n;) {
            struct dents *d = (void *)(buf + i);
            i += d->length;
            if (eq(d->name, ".") || eq(d->name, "..")) continue;
            entries++;
            struct statx st;
            if (mask) checked(statx(fd, d->name, AT_SYMLINK_NOFOLLOW, mask, &st), "walk statx");
            if (walk && (mask ? S_ISDIR(st.stx_mode) : d->type == DT_DIR)) {
                int sub = checked(openat(fd, d->name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW), "walk open");
                entries += directory(sub, block, walk, mask);
                checked(close(sub), "close walk dir");
            }
        }
    }
    free(buf);
    return entries;
}
static long long batch(const char *path, int count, const char *mode, unsigned depth,
                       unsigned mask, unsigned flags) {
    int fd = checked(open(path, O_RDONLY | O_DIRECTORY), "batch dir");
    char (*names)[32] = allocate((size_t)count * sizeof(*names));
    for (int i = 0; i < count; i++) {
        if (eq(path, "tree")) snprintf(names[i], sizeof(*names), "d%06d/f%07d", i / 1000, i);
        else snprintf(names[i], sizeof(*names), "f%07d", i);
    }
    unsigned char *buffers = allocate(depth * 1024);
    struct statx *stats = allocate(depth * sizeof(*stats));
    long long start = ns();
    if (eq(mode, "stat") || eq(mode, "read") || eq(mode, "openat") || eq(mode, "openat2")) {
        for (int i = 0; i < count; i++) {
            if (eq(mode, "stat")) {
                checked(statx(fd, names[i], AT_SYMLINK_NOFOLLOW, mask, stats), "batch stat");
                require((stats->stx_mask & mask) == mask, "missing batch stat fields");
            } else {
                struct open_how how = {.flags = O_RDONLY | O_CLOEXEC, .resolve = flags};
                int file = checked(eq(mode, "openat2") ? syscall(SYS_openat2, fd, names[i], &how, sizeof(how))
                                                       : openat(fd, names[i], O_RDONLY | O_CLOEXEC), "batch open");
                if (eq(mode, "read")) require(read_once(file, buffers, 1024) == 1024 && buffers[79] == '\n', "batch read");
                checked(close(file), "batch close");
            }
        }
    } else {
#ifndef NO_RING
        struct ring r;
        int reading = eq(mode, "ring-read") || eq(mode, "ring-read-split");
        int linked = eq(mode, "ring-read");
        ring_open(&r, depth * (linked ? 3 : 1));
        if (linked) {
            int *empty = allocate(depth * sizeof(*empty));
            for (unsigned i = 0; i < depth; i++) empty[i] = -1;
            checked(syscall(SYS_io_uring_register, r.fd, IORING_REGISTER_FILES, empty, depth), "register direct descriptors");
            free(empty);
        }
        if (!eq(mode, "ring-setup")) {
            int *files = allocate(depth * sizeof(*files));
            for (int base = 0; base < count; base += depth) {
                unsigned n = (unsigned)(count - base) < depth ? (unsigned)(count - base) : depth;
                for (unsigned i = 0; i < n; i++) {
                    if (!reading) {
                        struct io_uring_sqe *sqe = ring_add(&r, IORING_OP_STATX, fd, i);
                        sqe->addr = (uintptr_t)names[base + i];
                        sqe->off = (uintptr_t)&stats[i];
                        sqe->len = mask;
                        sqe->statx_flags = AT_SYMLINK_NOFOLLOW;
                        continue;
                    }
                    if (linked) {
                        struct io_uring_sqe *open_sqe = ring_add(&r, IORING_OP_OPENAT, fd, i * 3);
                        open_sqe->addr = (uintptr_t)names[base + i];
                        open_sqe->open_flags = O_RDONLY;
                        open_sqe->file_index = i + 1;
                        open_sqe->flags = IOSQE_IO_LINK;
                        files[i] = i;
                    } else {
                        files[i] = checked(openat(fd, names[base + i], O_RDONLY | O_CLOEXEC), "split open");
                    }
                    struct io_uring_sqe *read_sqe = ring_add(&r, IORING_OP_READ, files[i], linked ? i * 3 + 1 : i);
                    read_sqe->addr = (uintptr_t)(buffers + i * 1024);
                    read_sqe->len = 1024;
                    if (linked) {
                        read_sqe->flags = IOSQE_FIXED_FILE | IOSQE_IO_HARDLINK;
                        ring_add(&r, IORING_OP_CLOSE, 0, i * 3 + 2)->file_index = i + 1;
                    }
                }
                unsigned total = n * (linked ? 3 : 1);
                ring_enter(&r, total);
                for (unsigned i = 0; i < total; i++) {
                    struct completion cqe = ring_next(&r);
                    int result = ring_result(cqe);
                    if (reading && (!linked || cqe.user_data % 3 == 1)) {
                        unsigned slot = linked ? cqe.user_data / 3 : cqe.user_data;
                        require(result == 1024 && buffers[slot * 1024 + 79] == '\n', "ring read mismatch");
                    }
                    if (!reading) require((stats[cqe.user_data].stx_mask & mask) == mask, "missing ring stat fields");
                }
                if (reading && !linked)
                    for (unsigned i = 0; i < n; i++) checked(close(files[i]), "split close");
            }
            free(files);
        }
        ring_close(&r);
#else
        require(0, "built without ring support");
#endif
    }
    long long elapsed = ns() - start;
    free(stats);
    free(buffers);
    free(names);
    checked(close(fd), "close batch dir");
    return elapsed;
}
int main(int argc, char **a) {
    require(argc >= 3, "missing command or path");
    long long elapsed = 0;
    unsigned long long result = 0;
    if (eq(a[1], "fixture")) { fixture(a[2], atol(a[3])); return 0; }
    if (eq(a[1], "entries")) { make_entries(a[2], atol(a[3]), atoi(a[4]), atol(a[5])); return 0; }
    if (eq(a[1], "write")) {
        elapsed = save(a[2], a[3], a[4], atol(a[5]), atoi(a[6]), atoi(a[7]));
    } else if (eq(a[1], "read")) {
        int repeat = atoi(a[6]);
        for (int i = 0; i < repeat; i++) {
            if (atoi(a[7])) {
                int fd = checked(open(a[2], O_RDONLY), "evict open");
                int error = posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED);
                if (error) { errno = error; fail("fadvise"); }
                checked(close(fd), "evict close");
            }
            long long start = ns();
            result = read_file(a[2], a[3], atol(a[4]), atol(a[5]));
            elapsed += ns() - start;
        }
    } else if (eq(a[1], "copy")) {
        elapsed = copy_file(a[2], "copy-stage", a[3], atoi(a[4]), atol(a[5]));
    } else if (eq(a[1], "dir")) {
        long long start = ns();
        int fd = checked(open(a[2], O_RDONLY | O_DIRECTORY), "directory");
        result = directory(fd, atol(a[3]), atoi(a[4]), strtoul(a[5], NULL, 0));
        checked(close(fd), "close directory");
        elapsed = ns() - start;
        require(result == strtoull(a[6], NULL, 0), "directory count mismatch");
    } else if (eq(a[1], "batch")) {
        elapsed = batch(a[2], atoi(a[3]), a[4], atoi(a[5]), strtoul(a[6], NULL, 0), strtoul(a[7], NULL, 0));
    } else {
        require(0, "unknown command");
    }
    printf("%lld\t%ld\t%llu\t%llu\n", elapsed, rss(), result, calls);
}
