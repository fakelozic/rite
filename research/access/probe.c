#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/landlock.h>
#include <linux/openat2.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

static void check(int condition, const char *label) {
    if (condition) return;
    fprintf(stderr, "%s: %s\n", label, strerror(errno));
    exit(1);
}

static void file_rule(int rules, const char *name, unsigned long long access) {
    struct landlock_path_beneath_attr rule = {.allowed_access = access};
    rule.parent_fd = open(name, O_PATH | O_CLOEXEC);
    check(rule.parent_fd >= 0, name);
    check(syscall(SYS_landlock_add_rule, rules, LANDLOCK_RULE_PATH_BENEATH, &rule, 0) == 0, "add file rule");
    close(rule.parent_fd);
}

static int denied_open(const char *path, int flags) {
    int fd = open(path, flags);
    if (fd >= 0) close(fd);
    return fd == -1 && errno == EACCES;
}

int main(int argc, char **argv) {
    char own[4096];
    if (argc == 3 && strcmp(argv[1], "exec-child") == 0) {
        check(denied_open(argv[2], O_RDONLY), "exec child read should fail with EACCES");
        check(prctl(PR_GET_NO_NEW_PRIVS, 0L, 0L, 0L, 0L) == 1, "exec child no_new_privs");
        puts("exec child: undeclared read returned EACCES and no_new_privs=1");
        return 0;
    }
    long abi = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
    check(abi >= 1, "landlock_create_ruleset version");
    long errata = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_ERRATA);
    check(errata >= 0, "landlock_create_ruleset errata");
    printf("Landlock ABI %ld, errata %#lx\n", abi, (unsigned long)errata);
    if (argc == 2 && strcmp(argv[1], "version") == 0) return 0;
    check(abi >= 11, "behavior probe requires ABI 11");
    check(argc == 2, "pass absolute scratch directory");
    ssize_t len = readlink("/proc/self/exe", own, sizeof(own) - 1);
    check(len > 0, "self path");
    own[len] = 0;
    check(chdir(argv[1]) == 0, "scratch cwd");
    char fixture[] = "landlock-fixture-XXXXXX";
    check(mkdtemp(fixture) != NULL, "mkdtemp");
    check(chdir(fixture) == 0, "fixture cwd");
    int old = open("undeclared", O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    int allowed = open("declared", O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    check(old >= 0 && allowed >= 0, "fixture files");
    check(write(old, "x", 1) == 1, "fixture write");
    close(allowed);
    check(symlink("/proc/version", "escape") == 0, "fixture symlink");
    int dirfd = open(".", O_PATH | O_DIRECTORY | O_CLOEXEC);
    check(dirfd >= 0, "fixture dir fd");
    struct open_how how = {.flags = O_PATH | O_CLOEXEC, .resolve = RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS};
    check(syscall(SYS_openat2, dirfd, "escape", &how, sizeof(how)) == -1 && errno == EXDEV, "openat2 confined absolute symlink");
    close(dirfd);
    puts("openat2 beneath: absolute symlink escape returned EXDEV");

    struct landlock_ruleset_attr attr = {
        .handled_access_fs = LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_READ_FILE |
            LANDLOCK_ACCESS_FS_WRITE_FILE | LANDLOCK_ACCESS_FS_TRUNCATE,
        .handled_access_net = LANDLOCK_ACCESS_NET_BIND_TCP | LANDLOCK_ACCESS_NET_CONNECT_TCP |
            LANDLOCK_ACCESS_NET_BIND_UDP | LANDLOCK_ACCESS_NET_CONNECT_SEND_UDP,
    };
    int rules = syscall(SYS_landlock_create_ruleset, &attr, sizeof(attr), 0);
    check(rules >= 0, "create ruleset");
    file_rule(rules, "declared", LANDLOCK_ACCESS_FS_READ_FILE);
    file_rule(rules, own, LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_READ_FILE);
    check(syscall(SYS_landlock_restrict_self, rules,
        LANDLOCK_RESTRICT_SELF_TSYNC | LANDLOCK_RESTRICT_SELF_NO_NEW_PRIVS) == 0, "restrict self");
    close(rules);
    check(prctl(PR_GET_NO_NEW_PRIVS, 0L, 0L, 0L, 0L) == 1, "parent no_new_privs");
    allowed = open("declared", O_RDONLY | O_CLOEXEC);
    check(allowed >= 0, "read declared");
    close(allowed);
    check(denied_open("declared", O_WRONLY | O_TRUNC), "write declared should fail with EACCES");
    check(denied_open("undeclared", O_RDONLY), "read undeclared should fail with EACCES");
    char c;
    check(pread(old, &c, 1, 0) == 1 && c == 0x78, "pre-opened readable fd");
    close(old);
    puts("filesystem: declared read allowed; declared truncate/write and undeclared read returned EACCES; pre-opened fd remained readable");

    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons(18080),
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    int tcp = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    int udp = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    check(tcp >= 0 && udp >= 0, "socket creation");
    check(connect(tcp, (void *)&addr, sizeof(addr)) == -1 && errno == EACCES, "TCP connect denied");
    check(bind(tcp, (void *)&addr, sizeof(addr)) == -1 && errno == EACCES, "TCP bind denied");
    check(sendto(udp, "x", 1, 0, (void *)&addr, sizeof(addr)) == -1 && errno == EACCES, "UDP send denied");
    check(bind(udp, (void *)&addr, sizeof(addr)) == -1 && errno == EACCES, "UDP bind denied");
    close(tcp);
    close(udp);
    puts("loopback: TCP/UDP socket creation allowed; TCP connect/bind and UDP sendto/bind returned EACCES");

    fflush(stdout);
    pid_t child = fork();
    check(child >= 0, "fork");
    if (child == 0) {
        check(denied_open("undeclared", O_RDONLY), "fork child read should fail with EACCES");
        puts("fork child: undeclared read returned EACCES");
        fflush(stdout);
        execl(own, own, "exec-child", "undeclared", (char *)NULL);
        check(0, "exec static self");
    }
    int status;
    check(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0, "child result");
    return 0;
}
