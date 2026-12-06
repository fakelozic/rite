// SPDX-License-Identifier: MPL-2.0
// Fixed ASCII benchmark grammars. No parser, Unicode implementation or production fallback.
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <immintrin.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef unsigned char Byte;
typedef struct { const Byte *data; size_t len; } Text;
typedef struct { size_t start, end; } Span;

enum Case { RARE, FIELDS, ANCHORED, ABSENT, ALTERNATION, INSENSITIVE, DIGITS, CAPTURES };
enum Op { BYTE, SPLIT, BOL, SAVE, MATCH };
enum { PCS = 64, CLASSES = 64, ROWS = 128, SLOTS = 6 };
enum { HIT = 0x8000, DEAD = 0x4000, ROW = 0x3fff, UNKNOWN = 0xffff };

typedef struct {
    enum Op op;
    unsigned next, other;
    uint64_t bits[4];
} Inst;

typedef struct {
    Inst inst[PCS];
    unsigned len, start, accept, classes;
    uint8_t byte_class[256], representative[CLASSES];
    uint64_t incoming[PCS];
} Graph;

static unsigned emit(Graph *g, enum Op op, unsigned next, unsigned other) {
    assert(g->len < PCS);
    unsigned pc = g->len++;
    g->inst[pc] = (Inst){.op = op, .next = next, .other = other};
    return pc;
}

static void add_byte(Inst *in, unsigned c) {
    in->bits[c / 64] |= UINT64_C(1) << (c % 64);
}

static bool has_byte(const Inst *in, unsigned c) {
    return (in->bits[c / 64] >> (c % 64)) & 1;
}

// Builders take an explicit continuation, so concatenation is built right to left.
static unsigned lit(Graph *g, const char *s, unsigned next, bool fold) {
    for (size_t i = strlen(s); i > 0;) {
        unsigned c = (Byte)s[--i];
        next = emit(g, BYTE, next, 0);
        add_byte(&g->inst[next], c);
        if (fold) add_byte(&g->inst[next], c ^ 32);
    }
    return next;
}

static unsigned range(Graph *g, unsigned lo, unsigned hi, unsigned next) {
    unsigned pc = emit(g, BYTE, next, 0);
    for (unsigned c = lo; c <= hi; ++c) add_byte(&g->inst[pc], c);
    return pc;
}

static unsigned either(Graph *g, const char *a, const char *b, unsigned next) {
    unsigned first = lit(g, a, next, false);
    unsigned second = lit(g, b, next, false);
    return emit(g, SPLIT, first, second);
}

static unsigned dates(Graph *g, unsigned next, unsigned count) {
    while (count--) next = range(g, '0', '9', next);
    return next;
}

static unsigned save(Graph *g, bool captures, unsigned slot, unsigned next) {
    return captures ? emit(g, SAVE, next, slot) : next;
}

static void grammar(Graph *g, enum Case which) {
    unsigned end = g->accept = emit(g, MATCH, 0, 0);
    unsigned pc, loop, body;
    bool captures = which == CAPTURES;
    switch (which) {
    case RARE:
        g->start = lit(g, "ERROR", end, false);
        return;
    case FIELDS:
    case CAPTURES:
        pc = save(g, captures, 5, end);
        pc = dates(g, pc, 2);
        pc = range(g, '4', '5', pc);
        pc = save(g, captures, 4, pc);
        pc = lit(g, " code=", pc, false);
        pc = save(g, captures, 3, pc);
        pc = either(g, "auth", "api", pc);
        pc = save(g, captures, 2, pc);
        pc = lit(g, " service=", pc, false);
        pc = save(g, captures, 1, pc);
        pc = either(g, "WARN", "ERROR", pc);
        pc = save(g, captures, 0, pc);
        g->start = lit(g, "level=", pc, false);
        return;
    case ANCHORED:
        loop = emit(g, SPLIT, 0, end);
        body = range(g, 'a', 'z', loop);
        g->inst[loop].next = body;
        pc = lit(g, "Z level=WARN service=", body, false);
        for (unsigned i = 0; i < 8; ++i) {
            pc = range(g, '0', '9', pc);
            add_byte(&g->inst[pc], ':');
        }
        pc = lit(g, "T", pc, false);
        pc = dates(g, pc, 2);
        pc = lit(g, "-", pc, false);
        pc = dates(g, pc, 2);
        pc = lit(g, "2026-", pc, false);
        g->start = emit(g, BOL, pc, 0);
        return;
    case ABSENT:
        pc = lit(g, "expired", end, false);
        loop = emit(g, SPLIT, 0, pc);
        body = emit(g, BYTE, loop, 0);
        for (unsigned c = 0; c < 256; ++c)
            if (c != '\n') add_byte(&g->inst[body], c);
        g->inst[loop].next = body;
        pc = loop;
        for (unsigned i = 0; i < 16; ++i) {
            pc = range(g, '0', '9', pc);
            for (unsigned c = 'a'; c <= 'f'; ++c) add_byte(&g->inst[pc], c);
        }
        g->start = lit(g, "request_id=", pc, false);
        return;
    case ALTERNATION:
        pc = either(g, "ERROR", "TIMEOUT", end);
        body = lit(g, "WARN", end, false);
        g->start = emit(g, SPLIT, body, pc);
        return;
    case INSENSITIVE:
        g->start = lit(g, "wArN", end, true);
        return;
    case DIGITS:
        pc = lit(g, "-", dates(g, end, 2), false);
        g->start = dates(g, pc, 4);
        return;
    }
}

static unsigned take(uint64_t *bits) {
    unsigned pc = (unsigned)__builtin_ctzll(*bits);
    *bits &= *bits - 1;
    return pc;
}

static void prepare(Graph *g) {
    // Two bytes are equivalent if every consuming instruction and LF context agree.
    uint64_t signatures[CLASSES];
    for (unsigned c = 0; c < 256; ++c) {
        uint64_t sig = c == '\n' ? UINT64_C(1) << g->accept : 0;
        for (unsigned pc = 0; pc < g->len; ++pc)
            if (g->inst[pc].op == BYTE && has_byte(&g->inst[pc], c))
                sig |= UINT64_C(1) << pc;
        unsigned k = 0;
        while (k < g->classes && signatures[k] != sig) ++k;
        if (k == g->classes) {
            assert(k < CLASSES);
            signatures[k] = sig;
            g->representative[k] = (Byte)c;
            ++g->classes;
        }
        g->byte_class[c] = (uint8_t)k;
    }
    for (unsigned pc = 0; pc < g->len; ++pc) {
        const Inst *in = &g->inst[pc];
        if (in->op != MATCH) g->incoming[in->next] |= UINT64_C(1) << pc;
        if (in->op == SPLIT) g->incoming[in->other] |= UINT64_C(1) << pc;
    }
}

typedef struct { uint8_t len, hit, locked, pc[PCS]; } Key;
typedef struct { uint16_t next[CLASSES][2]; uint64_t set; } Reverse;
typedef struct {
    const Graph *g;
    unsigned nf, nr;
    uint16_t start[2];
    uint16_t next[ROWS * CLASSES];
    Key key[ROWS];
    Reverse r[ROWS];
} Cache;

// Ordered epsilon closure. The first accept cuts off lower-priority threads.
static void close_forward(const Graph *g, Key *key, uint64_t *seen, unsigned pc, bool bol) {
    uint64_t bit = UINT64_C(1) << pc;
    if (key->hit || (*seen & bit)) return;
    *seen |= bit;
    const Inst *in = &g->inst[pc];
    switch (in->op) {
    case MATCH:
        key->hit = key->locked = 1;
        return;
    case BYTE:
        key->pc[key->len++] = (uint8_t)pc;
        return;
    case BOL:
        if (!bol) return;
        break;
    case SAVE:
        break;
    case SPLIT:
        close_forward(g, key, seen, in->next, bol);
        close_forward(g, key, seen, in->other, bol);
        return;
    }
    close_forward(g, key, seen, in->next, bol);
}

static uint16_t intern_forward(Cache *c, const Key *key) {
    unsigned i = 0;
    while (i < c->nf && memcmp(key, &c->key[i], sizeof *key) != 0) ++i;
    if (i == c->nf) {
        assert(i < ROWS); // Fixture limit. Production would decline and fall back.
        c->key[i] = *key;
        memset(c->next + i * CLASSES, 0xff, CLASSES * sizeof c->next[0]);
        ++c->nf;
    }
    return (uint16_t)(i * CLASSES | (key->hit ? HIT : 0) | (key->locked && !key->len ? DEAD : 0));
}

static uint16_t forward_miss(Cache *c, unsigned row_offset, unsigned k) {
    const Graph *g = c->g;
    const Key *key = &c->key[row_offset / CLASSES];
    Key out = {.locked = key->locked};
    uint64_t seen = 0;
    unsigned byte = g->representative[k];
    bool bol = byte == '\n';
    for (unsigned i = 0; i < key->len && !out.hit; ++i) {
        const Inst *in = &g->inst[key->pc[i]];
        if (has_byte(in, byte)) close_forward(g, &out, &seen, in->next, bol);
    }
    if (!out.locked) close_forward(g, &out, &seen, g->start, bol);
    return c->next[row_offset + k] = intern_forward(c, &out);
}

static uint64_t close_reverse(const Graph *g, uint64_t set, bool bol) {
    uint64_t pending = set;
    while (pending) {
        uint64_t prev = g->incoming[take(&pending)] & ~set;
        while (prev) {
            unsigned pc = take(&prev);
            enum Op op = g->inst[pc].op;
            if (op == SPLIT || op == SAVE || (op == BOL && bol)) {
                uint64_t bit = UINT64_C(1) << pc;
                set |= bit;
                pending |= bit;
            }
        }
    }
    return set;
}

static uint16_t intern_reverse(Cache *c, uint64_t set) {
    unsigned i = 0;
    while (i < c->nr && c->r[i].set != set) ++i;
    if (i == c->nr) {
        assert(i < ROWS);
        c->r[i].set = set;
        memset(c->r[i].next, 0xff, sizeof c->r[i].next);
        ++c->nr;
    }
    return (uint16_t)(i | (set & (UINT64_C(1) << c->g->start) ? HIT : 0) | (!set ? DEAD : 0));
}

static uint16_t reverse_miss(Cache *c, unsigned row, unsigned k, bool bol) {
    const Graph *g = c->g;
    uint64_t set = c->r[row].set, prev = 0, out = 0;
    while (set) prev |= g->incoming[take(&set)];
    while (prev) {
        unsigned pc = take(&prev);
        const Inst *in = &g->inst[pc];
        if (in->op == BYTE && has_byte(in, g->representative[k])) out |= UINT64_C(1) << pc;
    }
    return c->r[row].next[k][bol] = intern_reverse(c, close_reverse(g, out, bol));
}

static bool bol_at(Text text, size_t pos) {
    return pos == 0 || text.data[pos - 1] == '\n';
}

static void init_cache(Cache *c, const Graph *g) {
    c->g = g;
    for (unsigned bol = 0; bol <= 1; ++bol) {
        Key key = {0};
        uint64_t seen = 0;
        close_forward(g, &key, &seen, g->start, bol != 0);
        c->start[bol] = intern_forward(c, &key);
    }
}

// Unanchored forward priority chooses the end. Anchored reverse finds the earliest
// accepting start for that end, even when a shorter reverse match is possible.
static bool dfa_find(Cache *c, Text text, size_t from, Span *span) {
    size_t pos = from, end = SIZE_MAX;
    uint16_t id = c->start[bol_at(text, pos)];
    for (;;) {
        if (id & HIT) end = pos;
        if ((id & DEAD) || pos == text.len) break;
        unsigned row = id & ROW;
        unsigned k = c->g->byte_class[text.data[pos++]];
        id = c->next[row + k];
        if (id == UNKNOWN) id = forward_miss(c, row, k);
    }
    if (end == SIZE_MAX) return false;

    size_t start = SIZE_MAX;
    pos = end;
    id = intern_reverse(c, close_reverse(c->g, UINT64_C(1) << c->g->accept, bol_at(text, pos)));
    for (;;) {
        if (id & HIT) start = pos;
        if ((id & DEAD) || pos == from) break;
        unsigned row = id & ROW;
        unsigned k = c->g->byte_class[text.data[--pos]];
        bool bol = bol_at(text, pos);
        id = c->r[row].next[k][bol];
        if (id == UNKNOWN) id = reverse_miss(c, row, k, bol);
    }
    assert(start != SIZE_MAX);
    *span = (Span){start, end};
    return true;
}

typedef struct { unsigned pc; size_t slots[SLOTS]; } Thread;
typedef struct { unsigned len; uint64_t seen; Thread threads[PCS]; } Queue;

static void close_capture(const Graph *g, Queue *q, unsigned pc, size_t pos, Text text,
                          const size_t slots[SLOTS]) {
    uint64_t bit = UINT64_C(1) << pc;
    if (q->seen & bit) return;
    q->seen |= bit;
    const Inst *in = &g->inst[pc];
    if (in->op == SAVE) {
        size_t saved[SLOTS];
        memcpy(saved, slots, sizeof saved);
        saved[in->other] = pos;
        close_capture(g, q, in->next, pos, text, saved);
    } else if (in->op == SPLIT) {
        close_capture(g, q, in->next, pos, text, slots);
        close_capture(g, q, in->other, pos, text, slots);
    } else if (in->op == BOL) {
        if (bol_at(text, pos)) close_capture(g, q, in->next, pos, text, slots);
    } else {
        Thread *t = &q->threads[q->len++];
        t->pc = pc;
        memcpy(t->slots, slots, sizeof t->slots);
    }
}

static void capture(const Graph *g, Text text, Span span, size_t slots[SLOTS]) {
    Queue queues[2];
    Queue *cur = &queues[0], *next = &queues[1];
    cur->len = 0;
    cur->seen = 0;
    for (unsigned i = 0; i < SLOTS; ++i) slots[i] = SIZE_MAX;
    close_capture(g, cur, g->start, span.start, text, slots);
    for (size_t pos = span.start; pos <= span.end; ++pos) {
        next->len = 0;
        next->seen = 0;
        for (unsigned i = 0; i < cur->len; ++i) {
            const Thread *t = &cur->threads[i];
            const Inst *in = &g->inst[t->pc];
            if (pos == span.end && in->op == MATCH) {
                memcpy(slots, t->slots, SLOTS * sizeof *slots);
                return;
            }
            if (pos < span.end && in->op == BYTE && has_byte(in, text.data[pos]))
                close_capture(g, next, in->next, pos + 1, text, t->slots);
        }
        Queue *old = cur;
        cur = next;
        next = old;
    }
    abort(); // The span must be accepted by the same graph.
}

typedef struct {
    unsigned offset;
    Byte a, b, c, fold;
} Probe;

static unsigned probe_mask(const Byte *p, Probe k) {
    __m256i x = _mm256_loadu_si256((const __m256i_u *)(p + k.offset));
    x = _mm256_or_si256(x, _mm256_set1_epi8((char)k.fold));
    __m256i hit = _mm256_cmpeq_epi8(x, _mm256_set1_epi8((char)k.a));
    if (k.b != k.a) hit = _mm256_or_si256(hit, _mm256_cmpeq_epi8(x, _mm256_set1_epi8((char)k.b)));
    if (k.c != k.a) hit = _mm256_or_si256(hit, _mm256_cmpeq_epi8(x, _mm256_set1_epi8((char)k.c)));
    return (unsigned)_mm256_movemask_epi8(hit);
}

static bool probe_byte(const Byte *p, Probe k) {
    unsigned x = p[k.offset] | k.fold;
    return x == k.a || x == k.b || x == k.c;
}

// Limits count candidate starts, so both probe loads stay in the input.
static size_t candidate(Text text, size_t pos, Probe a, Probe b) {
    unsigned last = a.offset > b.offset ? a.offset : b.offset;
    size_t limit = text.len > last ? text.len - last : 0;
    while (pos < limit && limit - pos >= 32) {
        unsigned hits = probe_mask(text.data + pos, a) & probe_mask(text.data + pos, b);
        if (hits) return pos + (unsigned)__builtin_ctz(hits);
        pos += 32;
    }
    for (; pos < limit; ++pos)
        if (probe_byte(text.data + pos, a) && probe_byte(text.data + pos, b)) return pos;
    return SIZE_MAX;
}

#define ONE(o, x) ((Probe){o, x, x, x, 0})
#define AT(s, p, literal) at(s, p, literal, sizeof(literal) - 1)

static bool at(Text text, size_t p, const char *literal, size_t length) {
    return p <= text.len && length <= text.len - p && memcmp(text.data + p, literal, length) == 0;
}

static bool digit(Byte c) { return c >= '0' && c <= '9'; }
static bool lower(Byte c) { return c >= 'a' && c <= 'z'; }

static bool digits(Text text, size_t p, unsigned count) {
    if (p > text.len || count > text.len - p) return false;
    for (unsigned i = 0; i < count; ++i)
        if (!digit(text.data[p + i])) return false;
    return true;
}

static bool fields(Text text, size_t p, size_t *end) {
    if (AT(text, p, "level=WARN service=")) p += sizeof("level=WARN service=") - 1;
    else if (AT(text, p, "level=ERROR service=")) p += sizeof("level=ERROR service=") - 1;
    else return false;
    if (AT(text, p, "auth code=")) p += sizeof("auth code=") - 1;
    else if (AT(text, p, "api code=")) p += sizeof("api code=") - 1;
    else return false;
    if (!digits(text, p, 3) || (text.data[p] != '4' && text.data[p] != '5')) return false;
    *end = p + 3;
    return true;
}

static bool anchored(Text text, size_t p, size_t *end) {
    if (!bol_at(text, p) || !AT(text, p, "2026-") || !digits(text, p + 5, 2) ||
        !digits(text, p + 8, 2) || !AT(text, p + 7, "-") || !AT(text, p + 10, "T") ||
        !AT(text, p + 19, "Z level=WARN service=")) return false;
    for (unsigned i = 11; i < 19; ++i) {
        Byte c = text.data[p + i];
        if (!digit(c) && c != ':') return false;
    }
    size_t e = p + 40;
    if (e == text.len || !lower(text.data[e])) return false;
    do { ++e; } while (e < text.len && lower(text.data[e]));
    *end = e;
    return true;
}

static size_t expired(Text text, size_t p) {
    while ((p = candidate(text, p, ONE(0, 'e'), ONE(6, 'd'))) != SIZE_MAX) {
        if (AT(text, p, "expired")) return p;
        ++p;
    }
    return SIZE_MAX;
}

static bool suffix_find(Text text, size_t from, Span *span) {
    size_t hit;
    while ((hit = expired(text, from)) != SIZE_MAX) {
        size_t first = hit;
        while (first > from && text.data[first - 1] != '\n') --first;

        const Byte *lf = memchr(text.data + hit + 7, '\n', text.len - hit - 7);
        Text line = {text.data, lf ? (size_t)(lf - text.data) : text.len};
        size_t last = hit, more;
        while ((more = expired(line, last + 1)) != SIZE_MAX) last = more;

        for (size_t p = first; p <= last && last - p >= 27; ++p) {
            if (!AT(line, p, "request_id=")) continue;
            bool hex = true;
            for (unsigned i = 11; i < 27; ++i) {
                Byte c = line.data[p + i];
                hex &= digit(c) || (c >= 'a' && c <= 'f');
            }
            if (hex) {
                *span = (Span){p, last + 7};
                return true;
            }
        }
        if (!lf) return false;
        from = line.len + 1;
    }
    return false;
}

static bool literal_find(enum Case which, Text text, size_t from, Span *span) {
    Probe a, b;
    unsigned offset = 0;
    switch (which) {
    case ABSENT: return suffix_find(text, from, span);
    case RARE: a = ONE(0, 'E'); b = ONE(4, 'R'); break;
    case FIELDS:
    case CAPTURES: a = ONE(5, '='); b = (Probe){6, 'W', 'E', 'E', 0}; break;
    case ANCHORED: a = ONE(0, 'l'); b = ONE(9, 'N'); offset = 21; break;
    case ALTERNATION: a = (Probe){0, 'W', 'E', 'T', 0}; b = (Probe){1, 'A', 'R', 'I', 0}; break;
    case INSENSITIVE: a = (Probe){0, 'w', 'w', 'w', 32}; b = (Probe){3, 'n', 'n', 'n', 32}; break;
    case DIGITS: a = b = ONE(0, '-'); offset = 4; break;
    default: abort();
    }
    size_t p = from + offset;
    while ((p = candidate(text, p, a, b)) != SIZE_MAX) {
        size_t start = p - offset, end = start;
        switch (which) {
        case RARE: if (AT(text, p, "ERROR")) end = p + 5; break;
        case FIELDS:
        case CAPTURES: (void)fields(text, p, &end); break;
        case ANCHORED: (void)anchored(text, start, &end); break;
        case ALTERNATION:
            if (AT(text, p, "WARN")) end = p + 4;
            else if (AT(text, p, "ERROR")) end = p + 5;
            else if (AT(text, p, "TIMEOUT")) end = p + 7;
            break;
        case INSENSITIVE:
            if ((text.data[p + 1] | 32) == 'a' && (text.data[p + 2] | 32) == 'r') end = p + 4;
            break;
        case DIGITS:
            if (digits(text, start, 4) && digits(text, p + 1, 2)) end = p + 3;
            break;
        default: abort();
        }
        if (end > start) {
            *span = (Span){start, end};
            return true;
        }
        ++p;
    }
    return false;
}

typedef struct { uint64_t count, spans, groups; } Digest;

static Digest scan(const Graph *g, Cache *c, enum Case which, Text text, bool dfa) {
    Digest out = {0};
    Span span;
    size_t from = 0;
    while (dfa ? dfa_find(c, text, from, &span) : literal_find(which, text, from, &span)) {
        assert(from <= span.start && span.start < span.end && span.end <= text.len);
        ++out.count;
        out.spans = (out.spans * 31 + span.start) * 31 + span.end;
        if (which == CAPTURES) {
            size_t slots[SLOTS];
            capture(g, text, span, slots);
            for (unsigned i = 0; i < SLOTS; ++i) out.groups = out.groups * 31 + slots[i];
        }
        from = span.end;
    }
    return out;
}

static uint64_t ns(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) != 0) abort();
    return (uint64_t)t.tv_sec * UINT64_C(1000000000) + (uint64_t)t.tv_nsec;
}

static Text load(const char *path) {
    FILE *file = fopen(path, "rb");
    if (!file || fseek(file, 0, SEEK_END) != 0) abort();
    long n = ftell(file);
    if (n < 0 || fseek(file, 0, SEEK_SET) != 0) abort();
    Byte *data = malloc(n ? (size_t)n : 1);
    if (!data || fread(data, 1, (size_t)n, file) != (size_t)n || fclose(file) != 0) abort();
    return (Text){data, (size_t)n};
}

static void expect_dfa(Graph *g, const char *input, size_t from, size_t start, size_t end) {
    Cache cache = {0};
    prepare(g);
    init_cache(&cache, g);
    Text text = {(const Byte *)input, strlen(input)};
    Span got;
    bool found = dfa_find(&cache, text, from, &got);
    if (start == SIZE_MAX) assert(!found);
    else assert(found && got.start == start && got.end == end);
}

static void self_test(void) {
    Graph g = {0};
    g.accept = emit(&g, MATCH, 0, 0);
    g.start = either(&g, "a", "ab", g.accept);
    expect_dfa(&g, "zab", 0, 1, 2);

    g = (Graph){0};
    g.accept = emit(&g, MATCH, 0, 0);
    g.start = either(&g, "ab", "a", g.accept);
    expect_dfa(&g, "zab", 0, 1, 3);

    g = (Graph){0};
    g.accept = emit(&g, MATCH, 0, 0);
    g.start = either(&g, "abc", "b", g.accept);
    expect_dfa(&g, "zab", 0, 2, 3);

    g = (Graph){0};
    g.accept = emit(&g, MATCH, 0, 0);
    g.start = either(&g, "b", "ab", g.accept);
    expect_dfa(&g, "zab", 0, 1, 3);

    for (unsigned lazy = 0; lazy < 2; ++lazy) {
        g = (Graph){0};
        g.accept = emit(&g, MATCH, 0, 0);
        unsigned loop = emit(&g, SPLIT, 0, 0);
        unsigned a = lit(&g, "a", loop, false);
        g.inst[loop].next = lazy ? g.accept : a;
        g.inst[loop].other = lazy ? a : g.accept;
        g.start = loop;
        expect_dfa(&g, "baaa", 1, 1, lazy ? 1 : 4);
    }

    g = (Graph){0};
    g.accept = emit(&g, MATCH, 0, 0);
    unsigned a = lit(&g, "a", g.accept, false);
    g.start = emit(&g, BOL, a, 0);
    expect_dfa(&g, "za\na", 1, 3, 4);

    g = (Graph){0};
    g.accept = emit(&g, MATCH, 0, 0);
    a = lit(&g, "a", g.accept, false);
    g.start = emit(&g, BOL, a, 0);
    expect_dfa(&g, "za", 1, SIZE_MAX, SIZE_MAX);
    puts("C DFA priority, empty match, reverse start and assertion checks passed (8)");
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "self-test") == 0) {
        self_test();
        return 0;
    }
    if (argc != 4) return 64;
    bool dfa = strcmp(argv[1], "dfa") == 0;
    if (!dfa && strcmp(argv[1], "literal") != 0) return 64;
    int which = atoi(argv[2]);
    assert(which >= RARE && which <= CAPTURES);
    Text text = load(argv[3]);
    Graph graph = {0};
    Cache cache = {0};
    uint64_t build = ns();
    grammar(&graph, (enum Case)which);
    if (dfa) {
        prepare(&graph);
        init_cache(&cache, &graph);
    }
    build = ns() - build;
    Digest expected = scan(&graph, &cache, (enum Case)which, text, dfa);
    uint64_t times[7];
    for (unsigned i = 0; i < 7; ++i) {
        uint64_t before = ns();
        Digest got = scan(&graph, &cache, (enum Case)which, text, dfa);
        times[i] = ns() - before;
        assert(got.count == expected.count && got.spans == expected.spans && got.groups == expected.groups);
    }
    printf("matches=%llu span_hash=%016llx capture_hash=%016llx build_ns=%llu bytes=%zu "
           "graph_bytes=%zu cache_bytes=%zu forward_states=%u reverse_states=%u byte_classes=%u scan_ns=[",
           (unsigned long long)expected.count, (unsigned long long)expected.spans,
           (unsigned long long)expected.groups, (unsigned long long)build, text.len,
           sizeof graph, dfa ? sizeof cache : 0, cache.nf, cache.nr, graph.classes);
    for (unsigned i = 0; i < 7; ++i)
        printf("%s%llu", i ? ", " : "", (unsigned long long)times[i]);
    puts("]");
    free((void *)text.data);
    return 0;
}
