/* Exercise Lua 5.4's standard C string construction with two concurrent pipes. */
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#include "lauxlib.h"

struct stream { char *buf; size_t len, cap; };

static void fail(const char *step) {
    perror(step);
    exit(1);
}

static int capture(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    const char *bytes = luaL_checkstring(L, 2);
    int out[2], err[2];
    if (pipe(out) || pipe(err)) fail("pipe");
    pid_t pid = fork();
    if (pid < 0) fail("fork");
    if (pid == 0) {
        close(out[0]);
        close(err[0]);
        if (dup2(out[1], 1) < 0 || dup2(err[1], 2) < 0) _exit(126);
        close(out[1]);
        close(err[1]);
        execl(path, path, "emit", bytes, (char *)NULL);
        _exit(127);
    }
    close(out[1]);
    close(err[1]);
    struct stream streams[2] = {{0}, {0}};
    struct pollfd fds[2] = {{out[0], POLLIN, 0}, {err[0], POLLIN, 0}};
    char chunk[65536];
    while (fds[0].fd >= 0 || fds[1].fd >= 0) {
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR) continue;
            fail("poll");
        }
        for (size_t i = 0; i < 2; ++i) {
            if (!fds[i].revents) continue;
            ssize_t n = read(fds[i].fd, chunk, sizeof(chunk));
            if (n < 0) {
                if (errno == EINTR) continue;
                fail("read");
            }
            if (n == 0) {
                close(fds[i].fd);
                fds[i].fd = -1;
                continue;
            }
            struct stream *s = &streams[i];
            size_t len = s->len + (size_t)n;
            if (len > s->cap) {
                s->cap = len + len / 2;
                s->buf = realloc(s->buf, s->cap);
                if (!s->buf) fail("realloc");
            }
            memcpy(s->buf + s->len, chunk, (size_t)n);
            s->len = len;
        }
    }
    int status;
    do { status = 0; } while (waitpid(pid, &status, 0) < 0 && errno == EINTR);
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) return luaL_error(L, "emitter failed");
    for (size_t i = 0; i < 2; ++i) {
        lua_pushlstring(L, streams[i].buf ? streams[i].buf : "", streams[i].len);
        free(streams[i].buf);
    }
    return 2;
}

int luaopen_capture(lua_State *L) {
    static const luaL_Reg lib[] = {{"run", capture}, {NULL, NULL}};
    luaL_newlib(L, lib);
    return 1;
}
