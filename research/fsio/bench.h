#ifndef RITE_RESEARCH_BENCH_H
#define RITE_RESEARCH_BENCH_H
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

static inline void fail(const char *what) {
    perror(what);
    exit(1);
}
static inline void require(int ok, const char *what) {
    if (!ok) {
        fprintf(stderr, "%s\n", what);
        exit(1);
    }
}
static inline int checked(int result, const char *what) {
    if (result < 0) fail(what);
    return result;
}
static inline long long ns(void) {
    struct timespec ts;
    checked(clock_gettime(CLOCK_MONOTONIC, &ts), "clock_gettime");
    return ts.tv_sec * 1000000000LL + ts.tv_nsec;
}
static inline long proc_kib(const char *key) {
    FILE *f = fopen("/proc/self/status", "r");
    if (!f) fail("process status");
    char line[256];
    long value = -1;
    while (fgets(line, sizeof(line), f)) {
        size_t size = strlen(key);
        if (strncmp(line, key, size) == 0) {
            value = atol(line + size);
            break;
        }
    }
    fclose(f);
    require(value >= 0, "missing process status measurement");
    return value;
}
static inline long rss(void) { return proc_kib("VmHWM:"); }
static inline long current_rss(void) { return proc_kib("VmRSS:"); }
static inline void *allocate(size_t size) {
    void *p = malloc(size ? size : 1);
    if (!p) fail("malloc");
    return p;
}
static inline ssize_t read_once(int fd, void *buf, size_t size) {
    ssize_t n;
    do n = read(fd, buf, size); while (n < 0 && errno == EINTR);
    if (n < 0) fail("read");
    return n;
}
static inline void write_all(int fd, const void *buf, size_t size) {
    const char *p = buf;
    while (size) {
        ssize_t n = write(fd, p, size);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) fail("write");
        require(n > 0, "zero-length write");
        p += n;
        size -= n;
    }
}
#endif
