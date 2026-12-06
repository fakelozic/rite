#ifndef RITE_RESEARCH_RING_H
#define RITE_RESEARCH_RING_H
#include "bench.h"
#include <linux/io_uring.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <stdatomic.h>

/* Single-owner ring for benchmarking. Every submission is completed before
 * reusing its buffers. Default CQ sizing, default kernel worker policy. */
struct ring {
    int fd;
    struct io_uring_sqe *sqes;
    struct io_uring_cqe *cqes;
    unsigned *sq_array;
    _Atomic unsigned *sq_tail, *cq_head, *cq_tail;
    unsigned sq_mask, cq_mask, pending, queued;
    void *sq, *cq;
    size_t sq_size, cq_size, sqe_size;
};

static inline void *ring_map(int fd, size_t size, long offset) {
    void *address = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, offset);
    if (address == MAP_FAILED) fail("ring mmap");
    return address;
}
static inline void ring_open(struct ring *r, unsigned depth) {
    struct io_uring_params p = {0};
    r->fd = checked(syscall(SYS_io_uring_setup, depth, &p), "io_uring_setup");
    r->sq_size = p.sq_off.array + p.sq_entries * sizeof(unsigned);
    r->cq_size = p.cq_off.cqes + p.cq_entries * sizeof(*r->cqes);
    if (p.features & IORING_FEAT_SINGLE_MMAP) {
        r->sq_size = r->sq_size > r->cq_size ? r->sq_size : r->cq_size;
        r->cq = r->sq = ring_map(r->fd, r->sq_size, IORING_OFF_SQ_RING);
    } else {
        r->sq = ring_map(r->fd, r->sq_size, IORING_OFF_SQ_RING);
        r->cq = ring_map(r->fd, r->cq_size, IORING_OFF_CQ_RING);
    }
    r->sqe_size = p.sq_entries * sizeof(*r->sqes);
    r->sqes = ring_map(r->fd, r->sqe_size, IORING_OFF_SQES);
    char *sq = r->sq, *cq = r->cq;
    r->sq_array = (void *)(sq + p.sq_off.array);
    r->sq_tail = (void *)(sq + p.sq_off.tail);
    r->cq_head = (void *)(cq + p.cq_off.head);
    r->cq_tail = (void *)(cq + p.cq_off.tail);
    r->cqes = (void *)(cq + p.cq_off.cqes);
    r->sq_mask = *(unsigned *)(sq + p.sq_off.ring_mask);
    r->cq_mask = *(unsigned *)(cq + p.cq_off.ring_mask);
    r->queued = r->pending = 0;
}
static inline void ring_close(struct ring *r) {
    checked(munmap(r->sqes, r->sqe_size), "munmap SQEs");
    if (r->cq != r->sq) checked(munmap(r->cq, r->cq_size), "munmap CQ");
    checked(munmap(r->sq, r->sq_size), "munmap SQ");
    checked(close(r->fd), "close ring");
}
static inline struct io_uring_sqe *ring_add(struct ring *r, int op, int fd, uintptr_t id) {
    require(r->queued <= r->sq_mask, "SQ overflow");
    unsigned tail = (atomic_load_explicit(r->sq_tail, memory_order_relaxed) + r->queued++) & r->sq_mask;
    r->sq_array[tail] = tail;
    struct io_uring_sqe *sqe = r->sqes + tail;
    *sqe = (struct io_uring_sqe){.opcode = op, .fd = fd, .user_data = id};
    return sqe;
}
static inline void ring_enter(struct ring *r, unsigned min) {
    unsigned count = r->queued;
    if (count) atomic_fetch_add_explicit(r->sq_tail, count, memory_order_release);
    r->queued = 0;
    r->pending += count;
    while (count || min) {
        int rc = syscall(SYS_io_uring_enter, r->fd, count, min, min ? IORING_ENTER_GETEVENTS : 0, NULL, 0);
        if (rc < 0 && errno == EINTR) continue;
        if (rc < 0) fail("io_uring_enter");
        require((unsigned)rc <= count, "bad enter result");
        count -= rc;
        min = 0;
    }
}
struct completion { uintptr_t user_data; int res; };
static inline struct completion ring_next(struct ring *r) {
    require(r->pending > 0, "CQ has no pending work");
    unsigned head = atomic_load_explicit(r->cq_head, memory_order_relaxed);
    while (head == atomic_load_explicit(r->cq_tail, memory_order_acquire)) ring_enter(r, 1);
    const struct io_uring_cqe *slot = r->cqes + (head & r->cq_mask);
    struct completion cqe = {slot->user_data, slot->res};
    atomic_store_explicit(r->cq_head, head + 1, memory_order_release);
    r->pending--;
    return cqe;
}
static inline int ring_result(struct completion cqe) {
    if (cqe.res < 0) {
        errno = -cqe.res;
        fail("SQE completion");
    }
    return cqe.res;
}
#endif
