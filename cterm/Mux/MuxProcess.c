#define _DARWIN_C_SOURCE 1
#include "MuxProcess.h"

#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <paths.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/termios.h>
#include <sys/wait.h>
#include <unistd.h>
#include <util.h>

extern char **environ;
extern int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t *, int)
    __attribute__((weak_import));

static int set_nonblocking_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) return errno;
    flags = fcntl(fd, F_GETFD);
    if (flags < 0 || fcntl(fd, F_SETFD, flags | FD_CLOEXEC) < 0) return errno;
    return 0;
}

static char *env_pair(const char *key, const char *value) {
    size_t k = strlen(key), v = strlen(value);
    char *result = malloc(k + v + 2);
    if (!result) return NULL;
    memcpy(result, key, k);
    result[k] = '=';
    memcpy(result + k + 1, value, v + 1);
    return result;
}

static bool env_key_equals(const char *entry, const char *key) {
    size_t n = strlen(key);
    return strncmp(entry, key, n) == 0 && entry[n] == '=';
}

static void free_environment(char **environment) {
    if (!environment) return;
    for (char **p = environment; *p; ++p) free(*p);
    free(environment);
}

static char **make_environment(
    const char *version,
    const char *fork_socket_path,
    uint32_t pane_number
) {
    static const char *override_keys[] = {
        "TERM", "COLORTERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION",
        "TERN_PANE_SOCKET", "TERN_PANE", "PI_BROWSER_TERN"
    };
    size_t count = 0;
    for (char **p = environ; *p; ++p) ++count;
    char **result = calloc(count + 8, sizeof(char *));
    if (!result) return NULL;
    size_t output = 0;
    for (char **p = environ; *p; ++p) {
        bool overridden = false;
        for (size_t i = 0; i < sizeof(override_keys) / sizeof(override_keys[0]); ++i) {
            if (env_key_equals(*p, override_keys[i])) { overridden = true; break; }
        }
        if (overridden) continue;
        result[output] = strdup(*p);
        if (!result[output++]) { free_environment(result); return NULL; }
    }
    size_t additions_start = output;
    result[output++] = env_pair("TERM", "xterm-256color");
    result[output++] = env_pair("COLORTERM", "truecolor");
    result[output++] = env_pair(
        "TERM_PROGRAM",
        fork_socket_path && *fork_socket_path ? "tern" : "cterm"
    );
    result[output++] = env_pair("TERM_PROGRAM_VERSION", version && *version ? version : "0.1.0");
    if (fork_socket_path && *fork_socket_path) {
        char pane[16];
        snprintf(pane, sizeof(pane), "%u", pane_number);
        result[output++] = env_pair("TERN_PANE_SOCKET", fork_socket_path);
        result[output++] = env_pair("TERN_PANE", pane);
        result[output++] = env_pair("PI_BROWSER_TERN", "0");
    }
    for (size_t i = additions_start; i < output; ++i) {
        if (!result[i]) { free_environment(result); return NULL; }
    }
    result[output] = NULL;
    return result;
}

static void child_failure(int fd, int32_t stage, int error) {
    cterm_spawn_error failure = {stage, error};
    const uint8_t *bytes = (const uint8_t *)&failure;
    size_t remaining = sizeof(failure);
    while (remaining > 0) {
        ssize_t wrote = write(fd, bytes, remaining);
        if (wrote > 0) { bytes += wrote; remaining -= (size_t)wrote; continue; }
        if (wrote < 0 && errno == EINTR) continue;
        break;
    }
    _exit(127);
}

int cterm_pty_spawn(
    uint16_t rows,
    uint16_t columns,
    uint16_t pixel_width,
    uint16_t pixel_height,
    const char *inherited_working_directory,
    const char *program_version,
    const char *fork_socket_path,
    uint32_t pane_number,
    int *out_master_fd,
    pid_t *out_pid,
    int *out_status_fd) {
    if (!out_master_fd || !out_pid || !out_status_fd) return EINVAL;
    *out_master_fd = -1; *out_pid = -1; *out_status_fd = -1;

    struct passwd *pw = getpwuid(getuid());
    if (!pw || !pw->pw_name || !pw->pw_dir || !pw->pw_shell) return errno ?: ENOENT;
    char *username = strdup(pw->pw_name);
    char *home = strdup(pw->pw_dir);
    char *shell = strdup(*pw->pw_shell ? pw->pw_shell : _PATH_BSHELL);
    char *cwd = inherited_working_directory && *inherited_working_directory
        ? strdup(inherited_working_directory) : NULL;
    char **environment = make_environment(program_version, fork_socket_path, pane_number);
    if (!username || !home || !shell || (inherited_working_directory && *inherited_working_directory && !cwd) || !environment) {
        int error = ENOMEM;
        free(username); free(home); free(shell); free(cwd); free_environment(environment);
        return error;
    }

    char command[PATH_MAX * 2];
    if (snprintf(command, sizeof(command), "exec -l '%s'", shell) >= (int)sizeof(command)) {
        free(username); free(home); free(shell); free(cwd); free_environment(environment);
        return ENAMETOOLONG;
    }
    bool hush = false;
    char hush_path[PATH_MAX];
    if (snprintf(hush_path, sizeof(hush_path), "%s/.hushlogin", home) < (int)sizeof(hush_path)) {
        hush = access(hush_path, F_OK) == 0;
    }

    int status_pipe[2];
    if (pipe(status_pipe) < 0) {
        int error = errno;
        free(username); free(home); free(shell); free(cwd); free_environment(environment);
        return error;
    }
    fcntl(status_pipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(status_pipe[1], F_SETFD, FD_CLOEXEC);

    struct winsize size = {
        .ws_row = rows ?: 24,
        .ws_col = columns ?: 80,
        .ws_xpixel = pixel_width,
        .ws_ypixel = pixel_height,
    };
    int master = -1;
    pid_t pid = forkpty(&master, NULL, NULL, &size);
    if (pid < 0) {
        int error = errno;
        close(status_pipe[0]); close(status_pipe[1]);
        free(username); free(home); free(shell); free(cwd); free_environment(environment);
        return error;
    }
    if (pid == 0) {
        close(status_pipe[0]);
        sigset_t empty;
        sigemptyset(&empty);
        sigprocmask(SIG_SETMASK, &empty, NULL);
        struct sigaction action;
        memset(&action, 0, sizeof(action));
        action.sa_handler = SIG_DFL;
        sigemptyset(&action.sa_mask);
        for (int signal_number = 1; signal_number < NSIG; ++signal_number) {
            if (signal_number != SIGKILL && signal_number != SIGSTOP) {
                sigaction(signal_number, &action, NULL);
            }
        }
        if ((!cwd || chdir(cwd) < 0) && chdir(home) < 0 && chdir("/") < 0) {
            child_failure(status_pipe[1], 1, errno);
        }
        char *argv[10];
        size_t a = 0;
        argv[a++] = "/usr/bin/login";
        if (hush) argv[a++] = "-q";
        argv[a++] = "-flp";
        argv[a++] = username;
        argv[a++] = "/bin/bash";
        argv[a++] = "--noprofile";
        argv[a++] = "--norc";
        argv[a++] = "-c";
        argv[a++] = command;
        argv[a] = NULL;
        execve(argv[0], argv, environment);
        child_failure(status_pipe[1], 2, errno);
    }

    close(status_pipe[1]);
    int error = set_nonblocking_cloexec(master);
    if (!error) error = set_nonblocking_cloexec(status_pipe[0]);
    free(username); free(home); free(shell); free(cwd); free_environment(environment);
    if (error) {
        close(master); close(status_pipe[0]); kill(-pid, SIGKILL); kill(pid, SIGKILL);
        return error;
    }
    *out_master_fd = master;
    *out_pid = pid;
    *out_status_fd = status_pipe[0];
    return 0;
}

int cterm_pty_resize(int master_fd, uint16_t rows, uint16_t columns,
                     uint16_t pixel_width, uint16_t pixel_height) {
    struct winsize size = {
        .ws_row = rows, .ws_col = columns,
        .ws_xpixel = pixel_width, .ws_ypixel = pixel_height,
    };
    return ioctl(master_fd, TIOCSWINSZ, &size) == 0 ? 0 : errno;
}

pid_t cterm_pty_foreground_pid(int master_fd) {
    pid_t pid = tcgetpgrp(master_fd);
    return pid < 0 ? 0 : pid;
}

int cterm_pty_echo_enabled(int master_fd, bool *out_enabled) {
    if (!out_enabled) return EINVAL;
    struct termios value;
    if (tcgetattr(master_fd, &value) < 0) return errno;
    *out_enabled = (value.c_lflag & ECHO) != 0;
    return 0;
}

int cterm_pty_wait(pid_t pid, int32_t *out_status, bool *out_exited) {
    if (!out_status || !out_exited) return EINVAL;
    int status = 0;
    pid_t result = waitpid(pid, &status, WNOHANG);
    if (result < 0) return errno;
    if (result == 0) { *out_exited = false; return 0; }
    *out_exited = true;
    if (WIFEXITED(status)) *out_status = WEXITSTATUS(status);
    else if (WIFSIGNALED(status)) *out_status = 128 + WTERMSIG(status);
    else *out_status = 0;
    return 0;
}

int cterm_pty_terminate(pid_t pid) {
    if (pid <= 0) return EINVAL;
    if (kill(-pid, SIGHUP) == 0 || errno == ESRCH) return 0;
    return errno;
}

int cterm_spawn_detached_mux(
    const char *executable_path,
    pid_t *out_pid
) {
    if (!executable_path || !out_pid) return EINVAL;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attrs;
    int result = posix_spawn_file_actions_init(&actions);
    if (result) return result;
    result = posix_spawnattr_init(&attrs);
    if (result) { posix_spawn_file_actions_destroy(&actions); return result; }

    int null_fd = open(_PATH_DEVNULL, O_RDWR | O_CLOEXEC);
    if (null_fd < 0) { result = errno; goto done; }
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
    if (responsibility_spawnattrs_setdisclaim) {
        responsibility_spawnattrs_setdisclaim(&attrs, 1);
    }
    char *const argv[] = {
        (char *)executable_path,
        "serve",
        "--auto-started",
        NULL
    };
    pid_t child = 0;
    result = posix_spawn(&child, executable_path, &actions, &attrs, argv, environ);
    if (result == 0) *out_pid = child;
done:
    if (null_fd >= 0) close(null_fd);
    posix_spawnattr_destroy(&attrs);
    posix_spawn_file_actions_destroy(&actions);
    return result;
}
