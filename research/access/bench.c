#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/landlock.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { WARMUPS = 8, SAMPLES = 128, MAX_RULES = 32 };

static void check(int ok, const char *what) {
    if (ok) return;
    perror(what);
    exit(1);
}

static uint64_t now(void) {
    struct timespec ts;
    check(clock_gettime(CLOCK_MONOTONIC_RAW, &ts) == 0, "clock");
    return (uint64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

static void install_filter(void) {
#if defined(__x86_64__) && !defined(__ILP32__)
    const unsigned int arch = AUDIT_ARCH_X86_64;
#elif defined(__aarch64__)
    const unsigned int arch = AUDIT_ARCH_AARCH64;
#else
#error "add this platform's audit architecture and ABI checks before benchmarking"
#endif
    struct sock_filter insns[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, arch, 1, 0),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
#if defined(__x86_64__)
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, 0x40000000, 0, 1),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
#endif
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_socket, 0, 1),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    struct sock_fprog prog = {.len = sizeof(insns) / sizeof(*insns), .filter = insns};
    check(syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_TSYNC, &prog) == 0,
          "install filter");
}

static void install_policy(int count, int abi8, int seccomp, char paths[][16]) {
    long abi = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
    check(abi >= (abi8 ? 8 : 11), "ABI for benchmark");
    const unsigned long long tcp = LANDLOCK_ACCESS_NET_BIND_TCP | LANDLOCK_ACCESS_NET_CONNECT_TCP;
    struct landlock_ruleset_attr attrs = {
        .handled_access_fs = LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR |
                             LANDLOCK_ACCESS_FS_WRITE_FILE | LANDLOCK_ACCESS_FS_EXECUTE |
                             LANDLOCK_ACCESS_FS_TRUNCATE | LANDLOCK_ACCESS_FS_REFER |
                             LANDLOCK_ACCESS_FS_IOCTL_DEV | LANDLOCK_ACCESS_FS_REMOVE_DIR |
                             LANDLOCK_ACCESS_FS_REMOVE_FILE | LANDLOCK_ACCESS_FS_MAKE_CHAR |
                             LANDLOCK_ACCESS_FS_MAKE_DIR | LANDLOCK_ACCESS_FS_MAKE_REG |
                             LANDLOCK_ACCESS_FS_MAKE_SOCK | LANDLOCK_ACCESS_FS_MAKE_FIFO |
                             LANDLOCK_ACCESS_FS_MAKE_BLOCK | LANDLOCK_ACCESS_FS_MAKE_SYM,
        .handled_access_net = tcp,
        .scoped = LANDLOCK_SCOPE_SIGNAL | LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET,
    };
    if (!abi8) {
        attrs.handled_access_fs |= LANDLOCK_ACCESS_FS_RESOLVE_UNIX;
        attrs.handled_access_net |= LANDLOCK_ACCESS_NET_BIND_UDP | LANDLOCK_ACCESS_NET_CONNECT_SEND_UDP;
    }
    int rules = syscall(SYS_landlock_create_ruleset, &attrs, offsetof(struct landlock_ruleset_attr, quiet_access_fs), 0);
    check(rules >= 0, "create");
    for (int i = 0; i < count; i++) {
        struct landlock_path_beneath_attr path = {
            .parent_fd = open(paths[i], O_PATH | O_DIRECTORY | O_CLOEXEC),
            .allowed_access = LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR,
        };
        check(path.parent_fd >= 0, "open rule directory");
        check(syscall(SYS_landlock_add_rule, rules, LANDLOCK_RULE_PATH_BENEATH, &path, 0) == 0,
              "add path");
        check(close(path.parent_fd) == 0, "close rule directory");
        struct landlock_net_port_attr net = {
            .allowed_access = LANDLOCK_ACCESS_NET_CONNECT_TCP, .port = 10000 + i,
        };
        check(syscall(SYS_landlock_add_rule, rules, LANDLOCK_RULE_NET_PORT, &net, 0) == 0,
              "add port");
    }
    unsigned int flags = LANDLOCK_RESTRICT_SELF_TSYNC;
    if (abi8) {
        check(prctl(PR_SET_NO_NEW_PRIVS, 1L, 0L, 0L, 0L) == 0, "set no_new_privs");
    } else {
        flags |= LANDLOCK_RESTRICT_SELF_NO_NEW_PRIVS;
    }
    check(syscall(SYS_landlock_restrict_self, rules, flags) == 0, "restrict");
    check(close(rules) == 0, "close ruleset");
    if (seccomp) install_filter();
}

int main(void) {
    char paths[MAX_RULES][16];
    for (int i = 0; i < MAX_RULES; i++) {
        snprintf(paths[i], sizeof(paths[i]), "root-%02d", i);
        check(mkdir(paths[i], 0700) == 0 || errno == EEXIST, "fixture directory");
    }
    const struct {
        const char *name;
        int count;
        int abi8;
        int seccomp;
    } cases[] = {
        {"clock-baseline", -1, 0, 0},
        {"abi8-mask-0+0+seccomp", 0, 1, 1},
        {"abi11-0+0", 0, 0, 0},
        {"abi11-0+0+seccomp", 0, 0, 1},
        {"abi11-4+4+seccomp", 4, 0, 1},
        {"abi11-32+32+seccomp", 32, 0, 1},
    };
    uint64_t *sample = mmap(NULL, sizeof(*sample), PROT_READ | PROT_WRITE,
                            MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    check(sample != MAP_FAILED, "shared result");
    for (int rep = -WARMUPS; rep < SAMPLES; rep++) {
        for (size_t i = 0; i < sizeof(cases) / sizeof(*cases); i++) {
            pid_t child = fork();
            check(child >= 0, "fork");
            if (child == 0) {
                uint64_t start = now();
                if (cases[i].count >= 0)
                    install_policy(cases[i].count, cases[i].abi8, cases[i].seccomp, paths);
                *sample = now() - start;
                _exit(0);
            }
            int status;
            struct rusage usage;
            check(wait4(child, &status, 0, &usage) == child, "wait");
            check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "child");
            if (rep >= 0) printf("case=%s sample=%d ns=%lu peak_rss_kib=%ld\n",
                                 cases[i].name, rep, (unsigned long)*sample, usage.ru_maxrss);
        }
    }
}
