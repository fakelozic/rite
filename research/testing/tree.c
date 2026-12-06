#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <inttypes.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>

enum { SITES = 1000, GROUP = 50, TESTS = 95, INPUTS = 32, WORDS = (SITES + 63) / 64 };
enum Op { INPUT, IMM, ADD, SUB, LE, LT, CHOOSE };
enum Mode { PLAIN, RECORD, SCHEMA };
typedef struct Node Node;
struct Node {
    enum Op op;
    uint32_t imm;
    const Node *a, *b, *c;
};
typedef struct {
    int mutant;
    uint64_t *hits;
} Context;

static Node roots[SITES], nodes[SITES][6];
static uint64_t hits[TESTS][WORDS];
static uint32_t expected[TESTS];
extern char **environ;

static void init(void)
{
    for (unsigned i = 0; i < SITES; ++i) {
        Node *n = nodes[i];
        n[0] = (Node){.op = INPUT};
        n[1] = (Node){.op = IMM, .imm = i % 2 ? i : i % 11};
        if (i % 2) {
            n[2] = (Node){.op = LE, .a = &n[0], .b = &n[1]};
            n[3] = (Node){.op = LT, .a = &n[0], .b = &n[1]};
            n[4] = (Node){.op = IMM, .imm = i + 17};
            n[5] = (Node){.op = IMM, .imm = i + 31};
            roots[i] = (Node){.op = CHOOSE, .a = &n[2], .b = &n[4], .c = &n[5]};
        } else {
            roots[i] = (Node){.op = ADD, .a = &n[0], .b = &n[1]};
        }
    }
}

static uint32_t eval(const Node *n, uint32_t x)
{
    switch (n->op) {
    case INPUT: return x;
    case IMM: return n->imm;
    case ADD: return eval(n->a, x) + eval(n->b, x);
    case SUB: return eval(n->a, x) - eval(n->b, x);
    case LE: return eval(n->a, x) <= eval(n->b, x);
    case LT: return eval(n->a, x) < eval(n->b, x);
    case CHOOSE: return eval(eval(n->a, x) ? n->b : n->c, x);
    }
    abort();
}

static Node changed(unsigned i)
{
    Node alt = roots[i];
    if (i % 2) alt.a = &nodes[i][3];
    else alt.op = SUB;
    return alt;
}

static unsigned first_site(unsigned t)
{
    return (t / 5) * GROUP;
}

static uint32_t input(unsigned i, unsigned sample, unsigned t)
{
    return i + (sample + t) % 7 + (i % 8 == 1);
}

static uint32_t mix(uint32_t acc, uint32_t value)
{
    return acc * UINT32_C(16777619) ^ value;
}

static uint32_t reference(unsigned t)
{
    uint32_t acc = 0;
    for (unsigned sample = 0; sample < INPUTS; ++sample) {
        for (unsigned i = first_site(t); i < first_site(t) + GROUP; ++i) {
            uint32_t x = input(i, sample, t);
            uint32_t value = i % 2 ? i + (x <= i ? 17 : 31) : x + i % 11;
            acc = mix(acc, value);
        }
    }
    return acc;
}

/* Constant mode at each caller lets the compiler remove the unused hooks. */
static inline __attribute__((always_inline))
uint32_t run_test(unsigned t, enum Mode mode, Context ctx)
{
    uint32_t acc = 0;
    for (unsigned sample = 0; sample < INPUTS; ++sample) {
        for (unsigned i = first_site(t); i < first_site(t) + GROUP; ++i) {
            if (mode == RECORD) ctx.hits[i / 64] |= UINT64_C(1) << (i % 64);
            const Node *root = &roots[i];
            Node alt;
            if (mode == SCHEMA && ctx.mutant == (int)i) {
                alt = changed(i);
                root = &alt;
            }
            acc = mix(acc, eval(root, input(i, sample, t)));
        }
    }
    return acc;
}

static bool covers(unsigned t, unsigned i)
{
    return (hits[t][i / 64] >> (i % 64)) & 1;
}

static void prepare(bool coverage)
{
    for (unsigned t = 0; t < TESTS; ++t) {
        expected[t] = reference(t);
        if (coverage && run_test(t, RECORD, (Context){.hits = hits[t]}) != expected[t])
            abort();
    }
}

static int fresh(const char *self, unsigned i)
{
    char id[16];
    snprintf(id, sizeof(id), "%u", i);
    char *argv[] = {(char *)self, "--child", id, NULL};
    pid_t pid;
    if (posix_spawn(&pid, self, NULL, NULL, argv, environ) != 0) abort();
    int status;
    pid_t waited;
    do { waited = waitpid(pid, &status, 0); } while (waited == -1 && errno == EINTR);
    if (waited != pid || !WIFEXITED(status)) abort();
    int result = WEXITSTATUS(status);
    if (!(result >= 129 && result <= 128 + TESTS) && result != TESTS) abort();
    return result;
}

static int child(unsigned i)
{
    roots[i] = changed(i);
    for (unsigned t = 0; t < TESTS; ++t)
        if (run_test(t, PLAIN, (Context){0}) != reference(t)) return 128 + t + 1;
    return TESTS;
}

static void baseline(bool record)
{
    uint32_t checksum = 0;
    for (unsigned round = 0; round < 256; ++round) {
        for (unsigned t = 0; t < TESTS; ++t) {
            uint32_t got = record ? run_test(t, RECORD, (Context){.hits = hits[t]})
                                  : run_test(t, PLAIN, (Context){0});
            if (got != expected[t]) abort();
            checksum = mix(checksum, got);
        }
    }
    printf("test_runs=%u checksum=%" PRIu32 "\n", 256 * TESTS, checksum);
}

static void mutate(const char *self, const char *mode)
{
    bool spawn = strcmp(mode, "fresh-full") == 0;
    bool patch = strcmp(mode, "patch-selected") == 0;
    bool full = spawn || strcmp(mode, "schema-full") == 0;
    bool early = strcmp(mode, "schema-selected-all") != 0;
    unsigned totals[3] = {0}; /* killed, survived, uncovered */
    unsigned runs = 0;
    uint32_t checksum = 0;
    for (unsigned i = 0; i < SITES; ++i) {
        bool covered = false;
        for (unsigned t = 0; t < TESTS; ++t) covered |= covers(t, i);
        bool killed = false;
        if (spawn) {
            int result = fresh(self, i);
            killed = result >= 128;
            runs += (unsigned)(killed ? result - 128 : result);
        } else {
            Node old = roots[i];
            if (patch) roots[i] = changed(i);
            for (unsigned t = 0; t < TESTS; ++t) {
                if (!full && !covers(t, i)) continue;
                ++runs;
                uint32_t got = patch ? run_test(t, PLAIN, (Context){0})
                                     : run_test(t, SCHEMA, (Context){.mutant = (int)i});
                killed |= got != expected[t];
                if (killed && early) break;
            }
            if (patch) roots[i] = old;
        }
        if (killed && !covered) abort();
        unsigned outcome = killed ? 0 : covered ? 1 : 2;
        ++totals[outcome];
        checksum = mix(checksum, outcome + 1);
    }
    printf("mutants=%u killed=%u survived=%u uncovered=%u test_runs=%u checksum=%" PRIu32 "\n",
           SITES, totals[0], totals[1], totals[2], runs, checksum);
}

int main(int argc, char **argv)
{
    init();
    if (argc == 3 && strcmp(argv[1], "--child") == 0) {
        unsigned i = (unsigned)strtoul(argv[2], NULL, 10);
        if (i >= SITES) return 250;
        return child(i);
    }
    if (argc != 2) return 250;
    if (strcmp(argv[1], "off") == 0 || strcmp(argv[1], "coverage") == 0) {
        prepare(false);
        baseline(strcmp(argv[1], "coverage") == 0);
    } else if (strcmp(argv[1], "fresh-full") == 0 || strcmp(argv[1], "schema-full") == 0 ||
               strcmp(argv[1], "schema-selected") == 0 || strcmp(argv[1], "schema-selected-all") == 0 ||
               strcmp(argv[1], "patch-selected") == 0) {
        prepare(true);
        mutate(argv[0], argv[1]);
    } else return 250;
    return 0;
}
