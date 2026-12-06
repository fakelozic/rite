#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define NOINLINE __attribute__((noinline, noipa))
typedef uint64_t Word;
typedef Word (*Call)(const void *, Word);

typedef struct { Word v[4]; } Flat;
typedef struct Link { const struct Link *parent; Word a, b; } Link;
typedef struct { Word *location; Word closed; } Cell;
typedef struct { Cell *slots[4]; } Upvalues;
typedef struct { volatile unsigned refs; Word value; } Box;
typedef struct { Box *slots[4]; } Boxed;

typedef union {
    Flat flat;
    Link links[2];
    struct { Flat locals; Cell cells[4]; Upvalues up; } open;
    Boxed boxed;
} Scratch;

typedef struct { Call call; void *env; } Closure;
typedef enum { DIRECT, FLAT, HEAP, LINKED, HEAP_LINKED, OPEN, CLOSED, BOXED } Repr;
static const char *names[] = {
    "direct-slots", "flat-stack", "flat-heap", "linked-stack", "linked-heap",
    "upvalue-open", "upvalue-closed", "flat-boxed"
};

static uint64_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * UINT64_C(1000000000) + t.tv_nsec;
}

static void *allocate(size_t bytes) {
    void *p = malloc(bytes);
    if (!p) abort();
    return p;
}

static NOINLINE Word callFlat(const void *env, Word x) {
    const Flat *c = env;
    return x + c->v[0] + c->v[1] + c->v[2] + c->v[3];
}

static NOINLINE Word callLinks(const void *env, Word x) {
    const Link *c = env;
    return x + c->a + c->b + c->parent->a + c->parent->b;
}

static NOINLINE Word callUpvalues(const void *env, Word x) {
    const Upvalues *c = env;
    return x + *c->slots[0]->location + *c->slots[1]->location
             + *c->slots[2]->location + *c->slots[3]->location;
}

static NOINLINE Word callBoxed(const void *env, Word x) {
    const Boxed *c = env;
    return x + c->slots[0]->value + c->slots[1]->value
             + c->slots[2]->value + c->slots[3]->value;
}

static NOINLINE Closure make(Repr repr, Scratch *s, Flat *outer, Box *boxes) {
    switch (repr) {
        case DIRECT: return (Closure){callFlat, outer};
        case FLAT:
            s->flat = *outer;
            return (Closure){callFlat, &s->flat};
        case HEAP: {
            Flat *env = allocate(sizeof *env);
            *env = *outer;
            return (Closure){callFlat, env};
        }
        case LINKED:
        case HEAP_LINKED: {
            Link *parent = repr == LINKED ? &s->links[0] : allocate(sizeof *parent);
            Link *child = repr == LINKED ? &s->links[1] : allocate(sizeof *child);
            *parent = (Link){NULL, outer->v[0], outer->v[1]};
            *child = (Link){parent, outer->v[2], outer->v[3]};
            return (Closure){callLinks, child};
        }
        case OPEN:
        case CLOSED: {
            Upvalues *env = repr == OPEN ? &s->open.up : allocate(sizeof *env);
            s->open.locals = *outer;
            for (size_t i = 0; i < 4; i++) {
                Cell *cell = repr == OPEN ? &s->open.cells[i] : allocate(sizeof *cell);
                *cell = (Cell){.location = &s->open.locals.v[i]};
                env->slots[i] = cell;
                if (repr == CLOSED) {
                    cell->closed = *cell->location;
                    cell->location = &cell->closed;
                }
            }
            return (Closure){callUpvalues, env};
        }
        case BOXED:
            for (size_t i = 0; i < 4; i++) {
                s->boxed.slots[i] = &boxes[i];
                boxes[i].refs += 1;
            }
            return (Closure){callBoxed, &s->boxed};
    }
    abort();
}

static NOINLINE void drop(Repr repr, Closure c) {
    switch (repr) {
        case HEAP: free(c.env); break;
        case HEAP_LINKED:
            free((void *)((Link *)c.env)->parent);
            free(c.env);
            break;
        case CLOSED: {
            Upvalues *env = c.env;
            for (size_t i = 0; i < 4; i++) free(env->slots[i]);
            free(env);
            break;
        }
        case BOXED: {
            Boxed *env = c.env;
            for (size_t i = 0; i < 4; i++) env->slots[i]->refs -= 1;
            break;
        }
        default: break;
    }
}

static uint64_t run(Repr repr, uint64_t n, unsigned chunk, bool filter) {
    Flat outer = {{3, 5, 7, 9}};
    Box boxes[] = {{1, 3}, {1, 5}, {1, 7}, {1, 9}};
    Scratch scratch;
    uint64_t sum = 0;
    for (uint64_t start = 0; start < n; start += chunk) {
        Closure c = make(repr, &scratch, &outer, boxes);
        uint64_t end = start + chunk;
        if (end > n) end = n;
        if (filter) {
            for (uint64_t i = start; i < end; i++) {
                if (!(c.call(c.env, i) & 1)) sum += i + 1;
            }
        } else {
            for (uint64_t i = start; i < end; i++) sum += c.call(c.env, i);
        }
        drop(repr, c);
    }
    for (size_t i = 0; i < 4; i++) assert(boxes[i].refs == 1);
    return sum;
}

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    size_t repr = strtoul(argv[1], NULL, 10);
    unsigned n = strtoul(argv[2], NULL, 10);
    if (repr >= sizeof names / sizeof *names || n == 0) return 2;
    printf("repr=%s n=%u flat=%zu linked_pair=%zu open_scratch=%zu closed_payload=%zu boxed=%zu closure=%zu\n",
           names[repr], n, sizeof(Flat), sizeof(Link[2]),
           sizeof(((Scratch *)0)->open), sizeof(Upvalues) + 4 * sizeof(Cell),
           sizeof(Boxed), sizeof(Closure));
    const unsigned chunks[] = {n, 1024, 1};
    for (size_t k = 0; k < sizeof chunks / sizeof *chunks; k++) {
        for (unsigned filter = 0; filter < 2; filter++) {
            uint64_t start = now();
            uint64_t sum = run(repr, n, chunks[k], filter);
            uint64_t elapsed = now() - start;
            uint64_t half = (n + 1) / 2;
            uint64_t expected = filter ? half * half : (uint64_t)n * (n - 1) / 2 + (uint64_t)24 * n;
            if (sum != expected) abort();
            printf("mode=%s chunk=%u ns=%" PRIu64 " sum=%" PRIu64 "\n",
                   filter ? "filter" : "map", chunks[k], elapsed, sum);
        }
    }
}
