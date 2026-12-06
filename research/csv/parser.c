/* Streaming syntax and byte decoding prototype. Build SCANNER=0 (byte), 1 (memchr), 2 (SSE2). */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if SCANNER == 2
#include <emmintrin.h>
#endif

enum { chunk = 65536, max_cell = 65536 };
enum state { start, bare, quoted, after_quote, after_cr };

static const unsigned char *scalar(const unsigned char *p, const unsigned char *end,
                                   unsigned char delimiter, int in_quote) {
    if (in_quote) {
        while (p < end && *p != '"') ++p;
    } else {
        while (p < end && *p != '"' && *p != delimiter && *p != '\r' && *p != '\n') ++p;
    }
    return p;
}

#if SCANNER == 1
static const unsigned char *find(const unsigned char *p, const unsigned char *end, int c) {
    const unsigned char *found = memchr(p, c, (size_t)(end - p));
    return found ? found : end;
}
#endif

static const unsigned char *special(const unsigned char *p, const unsigned char *end,
                                    unsigned char delimiter, int in_quote) {
#if SCANNER == 1
    if (in_quote) return find(p, end, '"');
    while (p < end) {
        /* Bound each search so dense delimiters never repeatedly scan the whole buffer. */
        const unsigned char *limit = end - p > 64 ? p + 64 : end;
        const unsigned char *hit = find(p, limit, delimiter);
        hit = find(p, hit, '"');
        hit = find(p, hit, '\n');
        hit = find(p, hit, '\r');
        if (hit < limit) return hit;
        p = limit;
    }
    return end;
#elif SCANNER == 2
    while (end - p >= 16) {
        __m128i bytes = _mm_loadu_si128((const __m128i_u *)p);
        __m128i hits = _mm_cmpeq_epi8(bytes, _mm_set1_epi8('"'));
        if (!in_quote) {
            hits = _mm_or_si128(hits, _mm_cmpeq_epi8(bytes, _mm_set1_epi8((char)delimiter)));
            hits = _mm_or_si128(hits, _mm_cmpeq_epi8(bytes, _mm_set1_epi8('\r')));
            hits = _mm_or_si128(hits, _mm_cmpeq_epi8(bytes, _mm_set1_epi8('\n')));
        }
        unsigned mask = (unsigned)_mm_movemask_epi8(hits);
        if (mask) return p + __builtin_ctz(mask);
        p += 16;
    }
#endif
    return scalar(p, end, delimiter, in_quote);
}

struct parser {
    uint64_t rows, fields, bytes, edge_sum;
    size_t len, columns, width, offset;
    unsigned char cell[max_cell];
    unsigned char delimiter;
    int dump;
    enum state state;
};

static int error_at(struct parser *p, const char *message, size_t offset) {
    fprintf(stderr, "row %llu column %zu byte %zu: %s\n",
            (unsigned long long)p->rows + 1, p->columns + 1, offset, message);
    return 0;
}

static int append(struct parser *p, const unsigned char *s, size_t n, size_t offset) {
    if (n > sizeof(p->cell) - p->len) return error_at(p, "cell limit", offset);
    memcpy(p->cell + p->len, s, n);
    p->len += n;
    return 1;
}

static void field(struct parser *p) {
    if (p->dump) {
        for (size_t i = 0; i < p->len; ++i) printf("%02x", p->cell[i]);
        putchar('|');
    }
    ++p->columns;
    ++p->fields;
    p->bytes += p->len;
    if (p->len) p->edge_sum += p->cell[0] + p->cell[p->len - 1];
    p->len = 0;
}

static int row(struct parser *p, size_t offset) {
    if (p->width && p->columns + 1 != p->width)
        return error_at(p, "wrong field count", offset);
    field(p);
    p->width = p->columns;
    p->columns = 0;
    ++p->rows;
    if (p->dump) putchar('\n');
    return 1;
}

static int parse(struct parser *p, const unsigned char *s, size_t len) {
    const unsigned char *end = s + len;
    for (const unsigned char *cur = s; cur < end;) {
        size_t pos = p->offset + (size_t)(cur - s);
        if (p->state == after_cr) {
            if (*cur++ != '\n') return error_at(p, "expected LF after CR", pos);
            if (!row(p, pos - 1)) return 0;
            p->state = start;
            continue;
        }
        if (p->state == start && *cur == '"') {
            p->state = quoted;
            ++cur;
            continue;
        }
        if (p->state != after_quote) {
            int inside = p->state == quoted;
            const unsigned char *stop = special(cur, end, p->delimiter, inside);
            if (stop != cur) {
                if (!append(p, cur, (size_t)(stop - cur), pos)) return 0;
                if (!inside) p->state = bare;
                pos += (size_t)(stop - cur);
                cur = stop;
                if (cur == end) break;
            }
            if (inside) {
                p->state = after_quote;
                ++cur;
                continue;
            }
        }
        unsigned char c = *cur++;
        if (p->state == after_quote && c == '"') {
            if (!append(p, &c, 1, pos)) return 0;
            p->state = quoted;
        } else if (c == p->delimiter) {
            field(p);
            p->state = start;
        } else if (c == '\n') {
            if (!row(p, pos)) return 0;
            p->state = start;
        } else if (c == '\r') {
            p->state = after_cr;
        } else {
            return error_at(p, p->state == after_quote ? "byte after closing quote" : "quote in bare field", pos);
        }
    }
    p->offset += len;
    return 1;
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    FILE *file = fopen(argv[1], "rb");
    if (!file) return 2;
    static struct parser parser;
    static unsigned char input[chunk];
    parser.dump = argc >= 3;
    parser.delimiter = argc >= 4 ? (unsigned char)argv[3][0] : ',';
    size_t block = argc >= 5 ? strtoul(argv[4], NULL, 10) : sizeof(input);
    if (block < 3 || block > sizeof(input)) return 2;
    size_t len;
    while ((len = fread(input, 1, block, file)) != 0) {
        size_t skip = parser.offset == 0 && len >= 3 && !memcmp(input, "\xef\xbb\xbf", 3) ? 3 : 0;
        parser.offset += skip;
        if (!parse(&parser, input + skip, len - skip)) return 1;
    }
    if (ferror(file) || fclose(file)) return 2;
    if (parser.state == quoted) return !error_at(&parser, "unclosed quote", parser.offset);
    if (parser.state == after_cr) return !error_at(&parser, "expected LF after CR", parser.offset);
    if ((parser.state != start || parser.columns) && !row(&parser, parser.offset)) return 1;
    if (!parser.dump) {
        printf("%llu %llu %llu %llu\n", (unsigned long long)parser.rows,
               (unsigned long long)parser.fields, (unsigned long long)parser.bytes,
               (unsigned long long)parser.edge_sum);
    }
    return 0;
}
