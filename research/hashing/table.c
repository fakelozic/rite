#define _GNU_SOURCE
#include <assert.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/syscall.h>
#include <unistd.h>
#include <time.h>

// LAYOUT: 0 = linear, 1 = Robin Hood, 2 = ordered dense.
#if STRING_KEYS
typedef struct { char bytes[12]; } Key;
#else
typedef uint64_t Key;
#endif
typedef struct { uint64_t hash; Key key; uint64_t value; } Entry;
typedef struct {
    Entry *entries;
    uint32_t *index;
    size_t buckets, capacity, live, used;
} Map;

static const uint64_t seed = UINT64_C(0x34ffa3d756e11c94);

static uint64_t clock_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * UINT64_C(1000000000) + t.tv_nsec;
}

static Key key_for(uint64_t id) {
#if STRING_KEYS
    Key key = {"key/"};
    const char hex[] = "0123456789abcdef";
    for (unsigned j = 0; j < 8; j++) key.bytes[11-j] = hex[id >> (4*j) & 15];
    return key;
#else
    return id * 4096 + 1;
#endif
}

static int compare_key(Key a, Key b) {
#if STRING_KEYS
    return memcmp(a.bytes, b.bytes, sizeof a.bytes);
#else
    return (a > b) - (a < b);
#endif
}

static uint64_t hash_key(Key k) {
#if STRING_KEYS
    uint64_t a;
    uint32_t b;
    memcpy(&a, k.bytes, 8);
    memcpy(&b, k.bytes + 8, 4);
#else
    uint64_t a = k;
    uint64_t b = k;
#endif
    __uint128_t p = (__uint128_t)(a ^ UINT64_C(0xa0761d6478bd642f)) * (b ^ seed);
    uint64_t h = (uint64_t)p ^ (uint64_t)(p >> 64);
    p = (__uint128_t)(h ^ UINT64_C(0xe7037ed1a0b428db)) * (h ^ seed);
    h = (uint64_t)p ^ (uint64_t)(p >> 64);
    return h ? h : 1;
}

static void *checked_calloc(size_t count, size_t size) {
    void *p = calloc(count, size);
    if (!p) { perror("calloc"); exit(1); }
    return p;
}

static Map reserve(size_t n) {
    Map m = {.buckets = 8, .capacity = n};
    while (m.buckets * 7 < n * 8) m.buckets *= 2;
    m.entries = checked_calloc(LAYOUT == 2 ? n : m.buckets, sizeof *m.entries);
    if (LAYOUT == 2) m.index = checked_calloc(m.buckets, sizeof *m.index);
    return m;
}

static size_t distance(Map *m, size_t at, uint64_t hash) {
    return (at - hash) & (m->buckets - 1);
}

static size_t find(Map *m, Key key, uint64_t h) {
    size_t at = h & (m->buckets - 1);
    size_t first_dead = SIZE_MAX;
    for (size_t probes = 0;; probes++) {
        Entry *e = &m->entries[at];
        if (LAYOUT == 2) {
            uint32_t i = m->index[at];
            if (i == 0) return first_dead == SIZE_MAX ? at : first_dead;
            if (i == UINT32_MAX) {
                if (first_dead == SIZE_MAX) first_dead = at;
                goto next;
            }
            e = &m->entries[i - 1];
        } else {
            if (!e->hash) return at;
            if (LAYOUT == 1 && distance(m, at, e->hash) < probes) return at;
        }
        if (e->hash == h && compare_key(e->key, key) == 0) return at;
    next:
        at = (at + 1) & (m->buckets - 1);
    }
}

static Entry *entry_at(Map *m, size_t at) {
    if (LAYOUT != 2) return &m->entries[at];
    uint32_t i = m->index[at];
    return i && i != UINT32_MAX ? &m->entries[i - 1] : NULL;
}

static bool matches(Entry *e, Key k, uint64_t h) {
    return e && e->hash == h && compare_key(e->key, k) == 0;
}

static void dense_rebuild(Map *m) {
    memset(m->index, 0, m->buckets * sizeof *m->index);
    size_t out = 0;
    for (size_t i = 0; i < m->used; i++) {
        Entry e = m->entries[i];
        if (!e.hash) continue;
        size_t at = e.hash & (m->buckets - 1);
        while (m->index[at]) at = (at + 1) & (m->buckets - 1);
        m->entries[out] = e;
        m->index[at] = ++out;
    }
    m->used = out;
    assert(out == m->live);
}

static void put(Map *m, Key k, uint64_t v) {
    uint64_t h = hash_key(k);
    size_t at = find(m, k, h);
    Entry *old = entry_at(m, at);
    if (matches(old, k, h)) { old->value = v; return; }
    assert(m->live < m->capacity);
    Entry new = {h, k, v};
    if (LAYOUT == 2) {
        if (m->used == m->capacity || m->used - m->live > m->buckets / 4) {
            dense_rebuild(m);
            at = find(m, k, h);
        }
        m->entries[m->used] = new;
        m->index[at] = ++m->used;
    } else if (LAYOUT == 0) {
        *old = new;
    } else {
        while (m->entries[at].hash) {
            Entry *cur = &m->entries[at];
            if (distance(m, at, new.hash) > distance(m, at, cur->hash)) {
                Entry tmp = *cur;
                *cur = new;
                new = tmp;
            }
            at = (at + 1) & (m->buckets - 1);
        }
        m->entries[at] = new;
    }
    m->live++;
}

static uint64_t get(Map *m, Key k) {
    uint64_t h = hash_key(k);
    Entry *e = entry_at(m, find(m, k, h));
    return matches(e, k, h) ? e->value : 0;
}

static bool remove_key(Map *m, Key k) {
    uint64_t h = hash_key(k);
    size_t at = find(m, k, h);
    Entry *e = entry_at(m, at);
    if (!matches(e, k, h)) return false;
    m->live--;
    if (LAYOUT == 2) {
        e->hash = 0;
        m->index[at] = UINT32_MAX;
        return true;
    }
    size_t mask = m->buckets - 1;
    size_t hole = at;
    for (size_t j = (hole+1) & mask; m->entries[j].hash; j = (j+1) & mask) {
        uint64_t h2 = m->entries[j].hash;
        if (LAYOUT == 1 && distance(m, j, h2) == 0) break;
        if (distance(m, j, h2) >= distance(m, j, hole)) {
            m->entries[hole] = m->entries[j];
            hole = j;
        }
    }
    m->entries[hole].hash = 0;
    return true;
}

static uint64_t iterate(Map *m) {
    uint64_t sum = 0;
    size_t scan = LAYOUT == 2 ? m->used : m->buckets;
    for (size_t i = 0; i < scan; i++) if (m->entries[i].hash) sum += m->entries[i].value;
    return sum;
}

static void drop(Map *m) { free(m->index); free(m->entries); }

static void self_test(void) {
    enum { n = 97 };
    Map m = reserve(n);
    uint64_t rng = 177, model[n] = {0};
    for (size_t j = 1; j < 40000; j++) {
        rng = rng * UINT64_C(6364136223846793005) + 1;
        size_t at = (rng >> 32) % n;
        if ((rng >> 20) & 1) {
            model[at] = j;
            put(&m, key_for(at), j);
        } else {
            assert(remove_key(&m, key_for(at)) == (model[at] != 0));
            model[at] = 0;
        }
        for (size_t i = 0; i < n; i++) assert(get(&m, key_for(i)) == model[i]);
    }
    drop(&m);
}

static int key_cmp(const void *p, const void *q) {
    return compare_key(((const Entry *)p)->key, ((const Entry *)q)->key);
}

static void sorted_view(Map *m, uint64_t expected) {
    uint64_t t = clock_ns();
    Entry *v = checked_calloc(m->live, sizeof *v);
    size_t next = 0;
    size_t scan = LAYOUT == 2 ? m->used : m->buckets;
    for (size_t i = 0; i < scan; i++) if (m->entries[i].hash) v[next++] = m->entries[i];
    assert(next == m->live);
    qsort(v, next, sizeof *v, key_cmp);
    uint64_t sum = 0;
    for (size_t i = 0; i < next; i++) sum += v[i].value;
    printf("sorted=%" PRIu64 "\n", clock_ns() - t);
    assert(sum == expected);
    for (size_t i = 1; i < next; i++) assert(compare_key(v[i-1].key, v[i].key) < 0);
    free(v);
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "check") == 0) { self_test(); return 0; }
    if (argc == 2 && (strcmp(argv[1], "seed") == 0 || strcmp(argv[1], "seed-syscall") == 0)) {
        const bool raw = strcmp(argv[1], "seed-syscall") == 0;
        uint64_t sample[2];
        for (size_t i = 0; i < 1000; i++) {
            const uint64_t t = clock_ns();
            const ssize_t bytes = raw ? syscall(SYS_getrandom, sample, sizeof sample, 0)
                                      : getrandom(sample, sizeof sample, 0);
            if (bytes != (ssize_t)sizeof sample) return 1;
            printf("%" PRIu64 "\n", clock_ns() - t);
        }
        return 0;
    }
    if (argc < 2) return 2;
    size_t n = strtoul(argv[1], NULL, 10);
    size_t d = n == 10000000 ? 8 : 128;
    assert(n >= d && n <= 10000000);
    uint64_t t = clock_ns(), elapsed[6], hit = 0, miss = 0;
    Map m = reserve(n);
    for (size_t i = 0; i < n; i++) put(&m, key_for(i*53%n), i+1);
    elapsed[0] = clock_ns()-t;
    t = clock_ns();
    for (size_t i = 0, id = 0; i < n; i++, id = (id+31) % n) hit += get(&m, key_for(id));
    elapsed[1] = clock_ns()-t;
    t = clock_ns();
    for (size_t i = 0, id = 0; i < n; i++, id = (id+31) % n) miss += get(&m, key_for(id+n));
    elapsed[2] = clock_ns()-t;
    t = clock_ns();
    uint64_t walk = iterate(&m);
    elapsed[3] = clock_ns()-t;
    t = clock_ns();
    for (size_t i = 0; i < d; i++) assert(remove_key(&m, key_for((i*n/d)*53%n)));
    elapsed[4] = clock_ns()-t;
    t = clock_ns();
    uint64_t after = iterate(&m);
    elapsed[5] = clock_ns()-t;
    uint64_t expected = n*(n+1)/2;
    assert(hit == expected && miss == 0 && walk == expected && m.live == n-d);
    for (size_t i = 0; i < d; i++) expected -= i*n/d+1;
    assert(after == expected);
    if (LAYOUT == 2) {
        size_t id = 0;
        for (size_t i = 0; i < m.used; i++) if (m.entries[i].hash) {
            assert(m.entries[i].value > id);
            id = m.entries[i].value;
        }
    }
    printf("insert=%" PRIu64 " hit=%" PRIu64 " miss=%" PRIu64 " iterate=%" PRIu64
           " delete=%" PRIu64 " after=%" PRIu64 " sum=%" PRIu64
           " table_bytes=%zu buckets=%zu entry=%zu\n", elapsed[0], elapsed[1], elapsed[2],
           elapsed[3], elapsed[4], elapsed[5], after,
           (LAYOUT == 2 ? n : m.buckets)*sizeof(Entry) + (LAYOUT == 2 ? m.buckets*4 : 0),
           m.buckets, sizeof(Entry));
    if (argc == 3) sorted_view(&m, after);
    drop(&m);
}
