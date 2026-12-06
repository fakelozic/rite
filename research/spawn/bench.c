#define _GNU_SOURCE
#include "../fsio/bench.h"
#ifndef NO_RING
#include "../fsio/ring.h"
#endif
#include <linux/sched.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>

#define MIB (1024UL * 1024)
#define STACK_SIZE 65536
#define BLOCK 65536
#define EP_EXIT 2

extern char **environ;
extern long raw_vfork_exec(const char *, char *const[], char *const[]);
extern long raw_clone3_exec(struct clone_args *, size_t, const char *, char *const[], char *const[]);

struct child {
    pid_t pid;
    int pidfd;
};

static int eq(const char *a, const char *b) { return strcmp(a, b) == 0; }

static void populate(unsigned mib) {
    long baseline = current_rss();
    size_t want = (size_t)mib * MIB;
    if (want <= (size_t)baseline * 1024) return;
    size_t bytes = want - baseline * 1024;
    volatile char *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) fail("resident memory mmap");
    checked(madvise((void *)p, bytes, MADV_NOHUGEPAGE), "MADV_NOHUGEPAGE");
    for (size_t at = 0; at < bytes; at += 4096) p[at] = (at / 4096) % 255 + 1;
}

static struct child start(const char *method, void *stack) {
    const char *path = "/bin/true";
    char *argv[] = {(char *)path, NULL};
    struct child c = {.pidfd = -1};
    if (eq(method, "fork")) {
        c.pid = fork();
        if (c.pid == 0) {
            execve(path, argv, environ);
            _exit(127);
        }
    } else if (eq(method, "posix")) {
        int rc = posix_spawn(&c.pid, path, NULL, NULL, argv, environ);
        if (rc) { errno = rc; c.pid = -1; }
    } else {
        long rc;
        if (eq(method, "vfork")) {
            rc = raw_vfork_exec(path, argv, environ);
        } else {
            struct clone_args args = {.exit_signal = SIGCHLD};
            if (!eq(method, "clone3-fork")) {
                args.flags = CLONE_VM | CLONE_VFORK;
                args.stack = (uintptr_t)stack;
                args.stack_size = STACK_SIZE;
            }
            if (eq(method, "clone3-pidfd")) {
                args.flags |= CLONE_PIDFD;
                args.pidfd = (uintptr_t)&c.pidfd;
            }
            rc = raw_clone3_exec(&args, sizeof(args), path, argv, environ);
        }
        if (rc < 0) { errno = -rc; c.pid = -1; }
        else c.pid = rc;
    }
    return c;
}

static void pidfd_add(struct child *c, int ep, unsigned id) {
    if (c->pidfd < 0) c->pidfd = checked(syscall(SYS_pidfd_open, c->pid, 0), "pidfd_open");
    if (ep >= 0) {
        struct epoll_event event = {.events = EPOLLIN, .data.u32 = id};
        checked(epoll_ctl(ep, EPOLL_CTL_ADD, c->pidfd, &event), "epoll add pidfd");
    }
}

static void reap(struct child c, const char *how) {
    if (eq(how, "waitpid")) {
        int status;
        pid_t rc;
        do rc = waitpid(c.pid, &status, 0); while (rc < 0 && errno == EINTR);
        checked(rc, "waitpid");
        require(WIFEXITED(status) && WEXITSTATUS(status) == 0, "child exit failed");
    } else {
        siginfo_t info;
        int rc;
        int fd = c.pidfd >= 0 && !eq(how, "waitid");
        do rc = waitid(fd ? P_PIDFD : P_PID, fd ? c.pidfd : c.pid, &info, WEXITED); while (rc < 0 && errno == EINTR);
        checked(rc, "waitid");
        require(info.si_pid == c.pid && info.si_code == CLD_EXITED && info.si_status == 0, "waitid child exit failed");
    }
    if (c.pidfd >= 0) checked(close(c.pidfd), "close pidfd");
}

static long long safe_poll(struct pollfd *p, unsigned n) {
    int rc;
    do rc = poll(p, n, -1); while (rc < 0 && errno == EINTR);
    return checked(rc, "poll");
}

static int safe_epoll(int ep, struct epoll_event *out, int n) {
    int rc;
    do rc = epoll_wait(ep, out, n, -1); while (rc < 0 && errno == EINTR);
    return checked(rc, "epoll_wait");
}

static void wait_children(struct child *children, unsigned n, const char *how, int ep, struct pollfd *fds) {
    if (eq(how, "poll")) {
        for (unsigned i = 0; i < n; i++) fds[i] = (struct pollfd){.fd = children[i].pidfd, .events = POLLIN};
        unsigned left = n;
        while (left) {
            safe_poll(fds, n);
            for (unsigned i = 0; i < n; i++) if (fds[i].revents) {
                require(fds[i].revents & POLLIN, "pidfd poll result");
                fds[i].fd = -1;
                reap(children[i], how);
                left--;
            }
        }
    } else if (eq(how, "epoll")) {
        unsigned left = n;
        while (left) {
            struct epoll_event events[64];
            int count = safe_epoll(ep, events, 64);
            for (int i = 0; i < count; i++) {
                require(events[i].events & EPOLLIN, "pidfd epoll result");
                struct child c = children[events[i].data.u32];
                // Another pre-exec fork child may still hold the same open
                // file description. Remove interest even if close would not.
                checked(epoll_ctl(ep, EPOLL_CTL_DEL, c.pidfd, NULL), "remove ready pidfd");
                reap(c, how);
                left--;
            }
        }
    } else {
        for (unsigned i = 0; i < n; i++) reap(children[i], how);
    }
}

static int cmp_ns(const void *a, const void *b) {
    long long x = *(const long long *)a, y = *(const long long *)b;
    return (x > y) - (x < y);
}
static void launches(const char *method, const char *how, unsigned mib, unsigned total, unsigned width) {
    struct child *children = allocate(width * sizeof(*children));
    struct pollfd *fds = allocate(width * sizeof(*fds));
    long long *samples = allocate(total * sizeof(*samples));
    void *stack = mmap(NULL, STACK_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_STACK, -1, 0);
    if (stack == MAP_FAILED) fail("child stack");
    populate(mib);
    long baseline = current_rss();
    int ep = eq(how, "epoll") ? checked(epoll_create1(EPOLL_CLOEXEC), "epoll_create1") : -1;
    long long begin = ns();
    for (unsigned first = 0; first < total; first += width) {
        unsigned n = total - first < width ? total - first : width;
        for (unsigned i = 0; i < n; i++) {
            long long before = ns();
            struct child c = start(method, stack);
            if (c.pid < 0) {
                int error = errno;
                wait_children(children, i, how, ep, fds);
                errno = error;
                fail(method);
            }
            if (eq(how, "poll") || ep >= 0) pidfd_add(&c, ep, i);
            children[i] = c;
            if (width == 1) wait_children(children, 1, how, ep, fds);
            samples[first + i] = ns() - before;
        }
        if (width > 1) wait_children(children, n, how, ep, fds);
    }
    long long elapsed = ns() - begin;
    qsort(samples, total, sizeof(*samples), cmp_ns);
    printf("%lld\t%ld\t%ld\t%lld\t%lld\t%u\t-\n", elapsed, rss(), baseline,
           samples[(total - 1) / 2], samples[((total * 95 + 99) / 100) - 1], total);
    if (ep >= 0) checked(close(ep), "close epoll");
    checked(munmap(stack, STACK_SIZE), "unmap child stack");
    free(samples);
    free(fds);
    free(children);
}

/* Measure waiting and bookkeeping alone, after 1000 children exit.
 * WNOWAIT establishes readiness without reaping. */
static void ready_wait(const char *how, unsigned n) {
    struct child *children = allocate(n * sizeof(*children));
    struct pollfd *fds = allocate(n * sizeof(*fds));
    populate(2);
    long baseline = current_rss();
    for (unsigned i = 0; i < n; i++) {
        children[i] = start("fork", NULL);
        if (children[i].pid < 0) {
            int error = errno;
            wait_children(children, i, "waitpid", -1, fds);
            errno = error;
            fail("ready fork");
        }
    }
    for (unsigned i = 0; i < n; i++) {
        siginfo_t info;
        int rc;
        do rc = waitid(P_PID, children[i].pid, &info, WEXITED | WNOWAIT);
        while (rc < 0 && errno == EINTR);
        checked(rc, "waitid WNOWAIT");
        require(info.si_code == CLD_EXITED && info.si_status == 0, "unexpected ready exit");
    }
    long long before = ns();
    int ep = eq(how, "epoll") ? checked(epoll_create1(EPOLL_CLOEXEC), "ready epoll") : -1;
    if (ep >= 0 || eq(how, "pidfd") || eq(how, "poll")) {
        for (unsigned i = 0; i < n; i++) pidfd_add(&children[i], ep, i);
    }
    wait_children(children, n, how, ep, fds);
    if (ep >= 0) checked(close(ep), "close ready epoll");
    long long elapsed = ns() - before;
    printf("%lld\t%ld\t%ld\t-\t-\t%u\t-\n", elapsed, rss(), baseline, n);
    free(fds);
    free(children);
}

struct capture {
    int fd;
    int sink;
    char *data;
    size_t used, capacity, expected;
    unsigned reads;
};

static void reserve(struct capture *s, int exact) {
    require(s->used <= s->expected, "capture overflow");
    if (s->capacity - s->used >= BLOCK) return;
    size_t cap = exact ? s->expected + BLOCK : s->capacity + s->capacity / 2 + BLOCK;
    require(cap > s->capacity, "capture cap");
    char *p = realloc(s->data, cap);
    if (!p) fail("capture buffer");
    s->data = p;
    s->capacity = cap;
}

static void drain(struct capture *s, int exact) {
    ssize_t n;
    if (s->sink < 0) reserve(s, exact);
    do {
        s->reads++;
        if (s->sink >= 0) n = splice(s->fd, NULL, s->sink, NULL, BLOCK, SPLICE_F_NONBLOCK);
        else n = read(s->fd, s->data + s->used, s->capacity - s->used);
    } while (n < 0 && errno == EINTR);
    if (n < 0 && errno == EAGAIN) return;
    if (n < 0) fail("pipe read/splice");
    if (n == 0) {
        checked(close(s->fd), "close capture reader");
        s->fd = -1;
    } else {
        s->used += n;
    }
}

#ifndef NO_RING
static void queue_read(struct ring *r, struct capture *s, unsigned id, int exact) {
    reserve(s, exact);
    struct io_uring_sqe *sqe = ring_add(r, IORING_OP_READ, s->fd, id);
    sqe->off = -1;
    sqe->addr = (uintptr_t)(s->data + s->used);
    sqe->len = s->capacity - s->used;
    s->reads++;
}
#endif

static void emit(size_t total) {
    char bytes[BLOCK];
    memset(bytes, 'x', sizeof(bytes));
    for (size_t at = 0; at < total / 2; at += BLOCK) {
        size_t left = total / 2 - at;
        size_t n = left < BLOCK ? left : BLOCK;
        write_all(1, bytes, n);
        write_all(2, bytes, n);
    }
}

static void capture(const char *self, const char *method, const char *buffer, int requested, const char *arg) {
    struct capture streams[2] = {{.sink = -1}, {.sink = -1}};
    size_t total = strtoull(arg, NULL, 10);
    int exact = eq(buffer, "exact");
    int ring_mode = eq(method, "ring");
    int pipe_size = 0;
    int pipes[2][2];
    long baseline = current_rss();
    long long begin = ns();
    for (unsigned i = 0; i < 2; i++) {
        checked(pipe2(pipes[i], O_CLOEXEC), "capture pipe");
        if (requested) checked(fcntl(pipes[i][0], F_SETPIPE_SZ, requested), "F_SETPIPE_SZ");
        pipe_size = checked(fcntl(pipes[i][0], F_GETPIPE_SZ), "F_GETPIPE_SZ");
        streams[i].fd = pipes[i][0];
        streams[i].expected = total / 2;
        if (!ring_mode) checked(fcntl(streams[i].fd, F_SETFL, O_NONBLOCK), "O_NONBLOCK");
        if (eq(buffer, "splice-null"))
            streams[i].sink = checked(open("/dev/null", O_WRONLY | O_CLOEXEC), "/dev/null");
        if (eq(buffer, "splice-file"))
            streams[i].sink = checked(open(i ? "cap-err" : "cap-out", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600), "capture file");
    }
    char *argv[] = {(char *)self, "emit", (char *)arg, NULL};
    posix_spawn_file_actions_t actions;
    int error = posix_spawn_file_actions_init(&actions);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, pipes[0][1], 1);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, pipes[1][1], 2);
    struct child c = {.pidfd = -1};
    if (!error) error = posix_spawn(&c.pid, self, &actions, NULL, argv, environ);
    if (error) { errno = error; fail("capture spawn"); }
    posix_spawn_file_actions_destroy(&actions);
    for (unsigned i = 0; i < 2; i++) checked(close(pipes[i][1]), "close parent writer");
    if (ring_mode) {
#ifndef NO_RING
        struct ring r;
        ring_open(&r, 8);
        pidfd_add(&c, -1, 0);
        ring_add(&r, IORING_OP_POLL_ADD, c.pidfd, EP_EXIT)->poll32_events = POLLIN;
        for (unsigned i = 0; i < 2; i++) queue_read(&r, &streams[i], i, exact);
        ring_enter(&r, 0);
        while (r.pending) {
            struct completion item = ring_next(&r);
            int n = ring_result(item);
            if (item.user_data == EP_EXIT) {
                require(n & POLLIN, "ring pidfd result");
                continue;
            }
            struct capture *s = &streams[item.user_data];
            if (n == 0) {
                checked(close(s->fd), "close ring reader");
                s->fd = -1;
            } else {
                s->used += n;
                queue_read(&r, s, item.user_data, exact);
                ring_enter(&r, 0);
            }
        }
        ring_close(&r);
#else
        require(0, "built without ring support");
#endif
    } else if (eq(method, "epoll")) {
        int ep = checked(epoll_create1(EPOLL_CLOEXEC), "capture epoll");
        pidfd_add(&c, ep, EP_EXIT);
        for (unsigned i = 0; i < 2; i++) {
            struct epoll_event event = {.events = EPOLLIN, .data.u32 = i};
            checked(epoll_ctl(ep, EPOLL_CTL_ADD, streams[i].fd, &event), "add capture pipe");
        }
        int exited = 0;
        while (!exited || streams[0].fd >= 0 || streams[1].fd >= 0) {
            struct epoll_event events[3];
            int n = safe_epoll(ep, events, 3);
            for (int i = 0; i < n; i++) {
                unsigned id = events[i].data.u32;
                if (id == EP_EXIT) {
                    exited = 1;
                    checked(epoll_ctl(ep, EPOLL_CTL_DEL, c.pidfd, NULL), "remove ready pidfd");
                } else {
                    drain(&streams[id], exact);
                }
            }
        }
        checked(close(ep), "close capture epoll");
    } else {
        pidfd_add(&c, -1, 0);
        struct pollfd fds[3] = {{.events = POLLIN}, {.events = POLLIN}, {.fd = c.pidfd, .events = POLLIN}};
        while (fds[2].fd >= 0 || streams[0].fd >= 0 || streams[1].fd >= 0) {
            for (unsigned i = 0; i < 2; i++) fds[i].fd = streams[i].fd;
            safe_poll(fds, 3);
            if (fds[2].revents) fds[2].fd = -1;
            for (unsigned i = 0; i < 2; i++) if (fds[i].revents) drain(&streams[i], exact);
        }
    }
    reap(c, "pidfd");
    long long elapsed = ns() - begin;
    for (unsigned i = 0; i < 2; i++) {
        struct capture *s = &streams[i];
        require(s->used == total / 2, "capture length mismatch");
        if (s->sink < 0) require(s->data[0] == 'x' && s->data[s->used - 1] == 'x', "capture content mismatch");
        if (s->sink >= 0) checked(close(s->sink), "close sink");
        if (eq(buffer, "splice-file")) {
            const char *name = i ? "cap-err" : "cap-out";
            struct stat s;
            checked(stat(name, &s), "stat capture output");
            require((size_t)s.st_size == total / 2, "spliced file length mismatch");
            checked(unlink(name), "remove capture file");
        }
        free(s->data);
    }
    printf("%lld\t%ld\t%ld\t-\t-\t%zu\tpipe=%d reads=%u\n",
           elapsed, rss(), baseline, total, pipe_size, streams[0].reads + streams[1].reads);
}

int main(int argc, char **a) {
    require(argc >= 3, "missing arguments");
    if (eq(a[1], "emit")) emit(strtoull(a[2], NULL, 10));
    else if (eq(a[1], "launch")) launches(a[2], a[3], atoi(a[4]), atoi(a[5]), atoi(a[6]));
    else if (eq(a[1], "ready")) ready_wait(a[2], atoi(a[3]));
    else if (eq(a[1], "capture")) capture(a[0], a[2], a[3], atoi(a[4]), a[5]);
    else require(0, "bad command");
}
