#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <linux/futex.h>
#include <linux/sched.h>
#include <pthread.h>
#include <sched.h>
#include <stdalign.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { max_workers = 16 };
static int cpus[max_workers];
static size_t ncpus;

static void require(int success, const char *message) {
    if (!success) {
        fprintf(stderr, "%s (errno=%d)\n", message, errno);
        exit(1);
    }
}

static void cpu_list(void) {
    cpu_set_t mask;
    require(!sched_getaffinity(0, sizeof(mask), &mask), "sched_getaffinity");
    for (int cpu = 0; cpu < CPU_SETSIZE && ncpus < max_workers; ++cpu)
        if (CPU_ISSET(cpu, &mask)) cpus[ncpus++] = cpu;
    require(ncpus != 0, "no available CPUs");
}

static void pin(size_t index) {
    cpu_set_t mask;
    CPU_ZERO(&mask);
    CPU_SET(cpus[index], &mask);
    require(!pthread_setaffinity_np(pthread_self(), sizeof(mask), &mask), "pin");
}

static uint64_t now(void) {
    struct timespec t;
    require(!clock_gettime(CLOCK_MONOTONIC, &t), "clock_gettime");
    return (uint64_t)t.tv_sec * 1000000000 + (uint64_t)t.tv_nsec;
}

static void start_thread(pthread_t *thread, void *(*fn)(void *), void *arg) {
    pthread_attr_t attr;
    require(!pthread_attr_init(&attr), "pthread_attr_init");
    require(!pthread_attr_setstacksize(&attr, 256 * 1024), "pthread_attr_setstacksize");
    require(!pthread_create(thread, &attr, fn, arg), "pthread_create");
    require(!pthread_attr_destroy(&attr), "pthread_attr_destroy");
}

static void join_thread(pthread_t thread) {
    require(!pthread_join(thread, NULL), "pthread_join");
}

static void wait_for(_Atomic uint32_t *word, uint32_t wanted) {
    for (;;) {
        uint32_t seen = atomic_load_explicit(word, memory_order_acquire);
        if (seen == wanted) return;
        long rc = syscall(SYS_futex, word, FUTEX_WAIT_PRIVATE, seen, NULL, NULL, 0);
        require(rc == 0 || errno == EINTR || errno == EAGAIN, "futex wait");
    }
}

static unsigned wake(_Atomic uint32_t *word, int count) {
    long rc = syscall(SYS_futex, word, FUTEX_WAKE_PRIVATE, count, NULL, NULL, 0);
    require(rc >= 0, "futex wake");
    return (unsigned)rc;
}

enum rc_mode { plain, independent, shared };
struct counter {
    alignas(64) volatile uint32_t plain;
    _Atomic uint32_t atomic;
};
struct ref_job {
    struct counter *counter;
    size_t worker;
    enum rc_mode mode;
};
static alignas(64) _Atomic uint32_t ready, go;
static const uint32_t ref_iterations = 8000000;

static void refs(struct ref_job *job) {
    struct counter *c = job->counter;
    if (job->mode == plain) {
        for (uint32_t i = 0; i < ref_iterations; ++i) ++c->plain;
        for (uint32_t i = 0; i < ref_iterations; ++i) --c->plain;
    } else {
        for (uint32_t i = 0; i < ref_iterations; ++i)
            atomic_fetch_add_explicit(&c->atomic, 1, memory_order_relaxed);
        for (uint32_t i = 0; i < ref_iterations; ++i)
            atomic_fetch_sub_explicit(&c->atomic, 1, memory_order_relaxed);
    }
}

static void *ref_worker(void *arg) {
    struct ref_job *job = arg;
    pin(job->worker);
    atomic_fetch_add_explicit(&ready, 1, memory_order_acq_rel);
    wake(&ready, 1);
    wait_for(&go, 1);
    refs(job);
    return NULL;
}

static void measure_refs(void) {
    static struct counter counters[max_workers];
    pthread_t threads[max_workers];
    struct ref_job jobs[max_workers];
    const char *names[] = {"plain-private", "atomic-private", "atomic-shared"};
    const size_t workers = ncpus;
    for (enum rc_mode mode = plain; mode <= shared; ++mode) {
        if (workers == 1 && mode == shared) continue;
        atomic_store(&ready, 0);
        atomic_store(&go, 0);
        for (size_t i = 0; i < workers; ++i) {
            jobs[i] = (struct ref_job){ &counters[mode == shared ? 0 : i], i, mode };
            if (workers > 1) start_thread(&threads[i], ref_worker, &jobs[i]);
        }
        if (workers > 1) wait_for(&ready, (uint32_t)workers);
        uint64_t start = now();
        if (workers == 1) {
            refs(&jobs[0]);
        } else {
            atomic_store_explicit(&go, 1, memory_order_release);
            wake(&go, INT_MAX);
            for (size_t i = 0; i < workers; ++i) join_thread(threads[i]);
        }
        uint64_t ns = now() - start;
        for (size_t i = 0; i < workers; ++i)
            require(counters[i].plain == 0 && atomic_load(&counters[i].atomic) == 0,
                    "unbalanced reference count");
        printf("refs mode=%s cores=%zu rmw=%zu ns=%" PRIu64 "\n",
               names[mode], workers, workers * 2 * ref_iterations, ns);
    }
}

struct ping {
    alignas(64) _Atomic uint32_t request;
    alignas(64) _Atomic uint32_t reply;
    unsigned reply_wakes;
};
static const uint32_t trips = 30000;

static void *ping_worker(void *arg) {
    struct ping *p = arg;
    pin(ncpus > 1 ? 1 : 0);
    for (uint32_t i = 1; i <= trips; ++i) {
        wait_for(&p->request, i);
        atomic_store_explicit(&p->reply, i, memory_order_release);
        p->reply_wakes += wake(&p->reply, 1);
    }
    return NULL;
}

static void measure_futex(void) {
    pthread_t thread;
    struct ping p = {0};
    unsigned request_wakes = 0;
    start_thread(&thread, ping_worker, &p);
    uint64_t start = now();
    for (uint32_t i = 1; i <= trips; ++i) {
        atomic_store_explicit(&p.request, i, memory_order_release);
        request_wakes += wake(&p.request, 1);
        wait_for(&p.reply, i);
    }
    uint64_t ns = now() - start;
    join_thread(thread);
    printf("futex cores=%zu round_trips=%u ns=%" PRIu64 " request_wakes=%u reply_wakes=%u\n",
           ncpus, trips, ns, request_wakes, p.reply_wakes);
}

struct pool {
    pthread_mutex_t mutex;
    pthread_cond_t work, idle;
    size_t ready, next, done, count, group, active;
    unsigned rounds;
    int stop;
    uint64_t *results;
};
struct pool_worker { struct pool *pool; size_t cpu; };

/* A deterministic unit of CPU work. Its answer is checked after the timed interval. */
__attribute__((noinline))
static uint64_t task(size_t index, unsigned rounds) {
    uint64_t value = index + 1;
    for (unsigned i = 0; i < rounds; ++i)
        value = (value ^ (value >> 11)) * UINT64_C(0x9e3779b97f4a7c15);
    return value;
}

static void *pool_work(void *arg) {
    const struct pool_worker *worker = arg;
    struct pool *p = worker->pool;
    pin(worker->cpu);
    pthread_mutex_lock(&p->mutex);
    ++p->ready;
    pthread_cond_signal(&p->idle);
    while (!p->stop) {
        if (p->next == p->count) {
            pthread_cond_wait(&p->work, &p->mutex);
            continue;
        }
        size_t first = p->next;
        size_t end = p->count - first < p->group ? p->count : first + p->group;
        p->next = end;
        unsigned rounds = p->rounds;
        pthread_mutex_unlock(&p->mutex);
        for (size_t i = first; i < end; ++i) p->results[i] = task(i, rounds);
        pthread_mutex_lock(&p->mutex);
        p->done += end - first;
        if (p->done == p->count) pthread_cond_signal(&p->idle);
    }
    pthread_mutex_unlock(&p->mutex);
    return NULL;
}

static void measure_pool(void) {
    struct pool p = {
        .mutex = PTHREAD_MUTEX_INITIALIZER, .work = PTHREAD_COND_INITIALIZER,
        .idle = PTHREAD_COND_INITIALIZER, .active = ncpus,
    };
    enum { tiny = 262144, large = 1024 };
    p.results = calloc(tiny, sizeof(*p.results));
    require(p.results != NULL, "allocate pool results");
    /* Pre-touch output so one backend does not pay all of the page faults. */
    for (size_t i = 0; i < tiny; ++i) p.results[i] = UINT64_MAX;
    pthread_t threads[max_workers];
    struct pool_worker workers[max_workers];
    for (size_t i = 0; i < p.active; ++i) {
        workers[i] = (struct pool_worker){ &p, i };
        start_thread(&threads[i], pool_work, &workers[i]);
    }
    pthread_mutex_lock(&p.mutex);
    while (p.ready != p.active) pthread_cond_wait(&p.idle, &p.mutex);
    pthread_mutex_unlock(&p.mutex);
    for (int workload = 0; workload < 2; ++workload) {
        unsigned rounds = workload ? 16384 : 1;
        size_t count = workload ? large : tiny;
        uint64_t start = now();
        for (size_t i = 0; i < count; ++i) p.results[i] = task(i, rounds);
        uint64_t ns = now() - start;
        uint64_t expected = 0;
        for (size_t i = 0; i < count; ++i) expected += p.results[i];
        printf("pool mode=direct core_set=%zu tasks=%zu rounds=%u group=0 ns=%" PRIu64 "\n",
               ncpus, count, rounds, ns);
        for (size_t group = 1; group <= (workload ? 8 : 64); group *= workload ? 8 : 64) {
            pthread_mutex_lock(&p.mutex);
            p.count = count;
            p.next = 0;
            p.done = 0;
            p.rounds = rounds;
            p.group = group;
            start = now();
            pthread_cond_broadcast(&p.work);
            while (p.done != count) pthread_cond_wait(&p.idle, &p.mutex);
            ns = now() - start;
            pthread_mutex_unlock(&p.mutex);
            uint64_t result = 0;
            for (size_t i = 0; i < count; ++i) result += p.results[i];
            require(result == expected, "pool result mismatch");
            printf("pool mode=queue core_set=%zu tasks=%zu rounds=%u group=%zu ns=%" PRIu64 "\n",
                   ncpus, count, rounds, group, ns);
        }
    }
    pthread_mutex_lock(&p.mutex);
    p.stop = 1;
    pthread_cond_broadcast(&p.work);
    pthread_mutex_unlock(&p.mutex);
    for (size_t i = 0; i < p.active; ++i) join_thread(threads[i]);
    pthread_mutex_destroy(&p.mutex);
    pthread_cond_destroy(&p.work);
    pthread_cond_destroy(&p.idle);
    free(p.results);
}

__attribute__((noinline))
static unsigned copy_once(const void *source, size_t bytes) {
    unsigned char *out = malloc(bytes);
    require(out != NULL, "allocate copy");
    memcpy(out, source, bytes);
    /* Make the complete copied range observable, without adding a full checksum pass. */
    __asm__ volatile("" : : "r"(out) : "memory");
    unsigned check = out[bytes - 1];
    free(out);
    return check;
}

static void measure_copy(void) {
    const size_t sizes[] = {1024, 65536, 4194304};
    for (size_t i = 0; i < sizeof(sizes) / sizeof(*sizes); ++i) {
        size_t bytes = sizes[i], copies = (512UL << 20) / bytes;
        void *source = malloc(bytes);
        require(source != NULL, "allocate copy source");
        memset(source, 1, bytes);
        require(copy_once(source, bytes) == 1, "warm up copy");
        uint64_t start = now();
        unsigned check = 0;
        for (size_t j = 0; j < copies; ++j) check += copy_once(source, bytes);
        uint64_t ns = now() - start;
        require(check == copies, "copy result mismatch");
        printf("copy bytes=%zu copies=%zu ns=%" PRIu64 "\n", bytes, copies, ns);
        free(source);
    }
}

static void kernel_calls(void) {
    _Atomic uint32_t word = 1;
    struct futex_waitv waiter = {.val = 0, .uaddr = (uintptr_t)&word,
                                 .flags = FUTEX_32 | FUTEX_PRIVATE_FLAG};
    long rc = syscall(SYS_futex_waitv, &waiter, 1, 0, NULL, CLOCK_MONOTONIC);
    printf("futex_waitv mismatch_errno=%d expected_EAGAIN=%d\n", rc < 0 ? errno : 0, EAGAIN);
    struct clone_args args = {.exit_signal = SIGCHLD};
    rc = syscall(SYS_clone3, &args, sizeof(args));
    if (rc == 0) _exit(0);
    if (rc < 0) {
        printf("clone3 child_errno=%d\n", errno);
        return;
    }
    int status;
    require(waitpid((pid_t)rc, &status, 0) == rc && status == 0, "reap clone3 child");
    puts("clone3 child_reaped=1");
}

int main(int argc, char **argv) {
    require(argc == 2, "usage: probe refs|futex|pool|copy|kernel");
    cpu_list();
    pin(0);
    if (!strcmp(argv[1], "refs")) measure_refs();
    else if (!strcmp(argv[1], "futex")) measure_futex();
    else if (!strcmp(argv[1], "pool")) measure_pool();
    else if (!strcmp(argv[1], "copy")) measure_copy();
    else if (!strcmp(argv[1], "kernel")) kernel_calls();
    else require(0, "unknown benchmark");
    return 0;
}
