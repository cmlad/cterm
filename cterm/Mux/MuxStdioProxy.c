// App-only (not part of the Linux cterm-mux build): MuxProcess.c is shared with cterm-mux, so
// changing it would force a daemonBuildTag bump and a server restart for no daemon change.

#include "MuxStdioProxy.h"

#include <errno.h>
#include <fcntl.h>
#include <paths.h>
#include <signal.h>
#include <spawn.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

extern char **environ;
#ifdef __APPLE__
extern int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t *, int)
    __attribute__((weak_import));
#endif

static int set_nonblocking_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) return errno;
    flags = fcntl(fd, F_GETFD);
    if (flags < 0 || fcntl(fd, F_SETFD, flags | FD_CLOEXEC) < 0) return errno;
    return 0;
}

int cterm_spawn_stdio_proxy(
    const char *const argv[],
    int *out_socket_fd,
    int *out_stderr_fd,
    pid_t *out_pid
) {
    if (!argv || !argv[0] || argv[0][0] != '/' || !out_socket_fd || !out_stderr_fd || !out_pid) {
        return EINVAL;
    }
    *out_socket_fd = -1;
    *out_stderr_fd = -1;
    *out_pid = -1;

    int pair[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) < 0) return errno;
    int err_pipe[2] = {-1, -1};
    if (pipe(err_pipe) < 0) {
        int e = errno;
        close(pair[0]); close(pair[1]);
        return e;
    }

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attrs;
    int result = posix_spawn_file_actions_init(&actions);
    if (result) {
        close(pair[0]); close(pair[1]); close(err_pipe[0]); close(err_pipe[1]);
        return result;
    }
    result = posix_spawnattr_init(&attrs);
    if (result) {
        posix_spawn_file_actions_destroy(&actions);
        close(pair[0]); close(pair[1]); close(err_pipe[0]); close(err_pipe[1]);
        return result;
    }

    result = posix_spawn_file_actions_adddup2(&actions, pair[1], STDIN_FILENO);
    if (!result) result = posix_spawn_file_actions_adddup2(&actions, pair[1], STDOUT_FILENO);
    if (!result) result = posix_spawn_file_actions_adddup2(&actions, err_pipe[1], STDERR_FILENO);
    if (!result) result = posix_spawn_file_actions_addclose(&actions, pair[0]);
    if (!result) result = posix_spawn_file_actions_addclose(&actions, pair[1]);
    if (!result) result = posix_spawn_file_actions_addclose(&actions, err_pipe[0]);
    if (!result) result = posix_spawn_file_actions_addclose(&actions, err_pipe[1]);
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    if (!result) result = posix_spawnattr_setflags(&attrs, POSIX_SPAWN_CLOEXEC_DEFAULT);
#endif
    pid_t child = 0;
    if (!result) {
        result = posix_spawn(&child, argv[0], &actions, &attrs, (char *const *)argv, environ);
    }

    posix_spawnattr_destroy(&attrs);
    posix_spawn_file_actions_destroy(&actions);
    close(pair[1]);
    close(err_pipe[1]);

    if (result) {
        close(pair[0]);
        close(err_pipe[0]);
        return result;
    }

    int err = set_nonblocking_cloexec(pair[0]);
    if (!err) err = set_nonblocking_cloexec(err_pipe[0]);
    if (err) {
        close(pair[0]); close(err_pipe[0]);
        kill(child, SIGTERM);
        return err;
    }
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    *out_socket_fd = pair[0];
    *out_stderr_fd = err_pipe[0];
    *out_pid = child;
    return 0;
}

int cterm_spawn_detached_argv(
    const char *const argv[],
    pid_t *out_pid
) {
    if (!argv || !argv[0] || argv[0][0] != '/' || !out_pid) {
        return EINVAL;
    }
    *out_pid = -1;

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attrs;
    int result = posix_spawn_file_actions_init(&actions);
    if (result) return result;
    result = posix_spawnattr_init(&attrs);
    if (result) {
        posix_spawn_file_actions_destroy(&actions);
        return result;
    }

    int null_fd = open(_PATH_DEVNULL, O_RDWR | O_CLOEXEC);
    if (null_fd < 0) {
        result = errno;
        goto done;
    }
    for (int fd = 0; fd <= 2; ++fd) {
        result = posix_spawn_file_actions_adddup2(&actions, null_fd, fd);
        if (result) goto done;
    }
    short flags = POSIX_SPAWN_SETPGROUP;
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    result = posix_spawnattr_setflags(&attrs, flags);
    if (result) goto done;
    result = posix_spawnattr_setpgroup(&attrs, 0);
    if (result) goto done;
#ifdef __APPLE__
    if (responsibility_spawnattrs_setdisclaim) {
        responsibility_spawnattrs_setdisclaim(&attrs, 1);
    }
#endif
    pid_t child = 0;
    result = posix_spawn(&child, argv[0], &actions, &attrs, (char *const *)argv, environ);
    if (result == 0) *out_pid = child;
done:
    if (null_fd >= 0) close(null_fd);
    posix_spawnattr_destroy(&attrs);
    posix_spawn_file_actions_destroy(&actions);
    return result;
}

int cterm_tty_winsize(int fd, uint16_t *out_rows, uint16_t *out_columns) {
    if (!out_rows || !out_columns) return EINVAL;
    struct winsize ws;
    if (ioctl(fd, TIOCGWINSZ, &ws) != 0) return errno;
    if (ws.ws_row == 0 || ws.ws_col == 0) return EINVAL;
    *out_rows = ws.ws_row;
    *out_columns = ws.ws_col;
    return 0;
}
