#ifdef __APPLE__
#define _DARWIN_C_SOURCE 1
#else
#define _GNU_SOURCE 1
#endif
#include "MuxProcess.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <paths.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#include <libproc.h>
#include <sys/un.h>
#include <sys/termios.h>
#include <util.h>
#else
#include <pty.h>
#include <termios.h>
#endif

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

static char *env_pair(const char *key, const char *value) {
    size_t k = strlen(key), v = strlen(value);
    char *result = malloc(k + v + 2);
    if (!result) return NULL;
    memcpy(result, key, k);
    result[k] = '=';
    memcpy(result + k + 1, value, v + 1);
    return result;
}

static bool env_key_equals_n(const char *entry, const char *key, size_t key_len) {
    return strncmp(entry, key, key_len) == 0 && entry[key_len] == '=';
}

static void free_string_array(char **array) {
    if (!array) return;
    for (char **p = array; *p; ++p) free(*p);
    free(array);
}

static bool env_list_set_entry(char ***list, size_t *len, size_t *cap, const char *entry) {
    const char *eq = strchr(entry, '=');
    if (!eq || eq == entry) return false;
    size_t key_len = (size_t)(eq - entry);
    char *copy = strdup(entry);
    if (!copy) return false;
    for (size_t i = 0; i < *len; ++i) {
        if (env_key_equals_n((*list)[i], entry, key_len)) {
            free((*list)[i]);
            (*list)[i] = copy;
            return true;
        }
    }
    if (*len + 2 > *cap) {
        size_t next_cap = *cap ? (*cap * 2) : 32;
        char **grown = realloc(*list, next_cap * sizeof(char *));
        if (!grown) { free(copy); return false; }
        *list = grown;
        *cap = next_cap;
    }
    (*list)[(*len)++] = copy;
    (*list)[*len] = NULL;
    return true;
}

static bool env_list_set_kv(char ***list, size_t *len, size_t *cap, const char *key, const char *value) {
    char *entry = env_pair(key, value);
    if (!entry) return false;
    bool ok = env_list_set_entry(list, len, cap, entry);
    free(entry);
    return ok;
}

static void env_list_unset(char **list, size_t *len, const char *key) {
    if (!list) return;
    size_t key_len = strlen(key);
    for (size_t i = 0; i < *len; ) {
        if (env_key_equals_n(list[i], key, key_len)) {
            free(list[i]);
            memmove(&list[i], &list[i + 1], (*len - i) * sizeof(char *));
            (*len)--;
        } else {
            ++i;
        }
    }
}

static const char *env_list_get(char *const *list, const char *key) {
    if (!list) return NULL;
    size_t key_len = strlen(key);
    for (char *const *p = list; *p; ++p) {
        if (env_key_equals_n(*p, key, key_len)) {
            return (*p) + key_len + 1;
        }
    }
    return NULL;
}

static char **make_environment(const cterm_pty_spawn_options *options) {
    size_t len = 0, cap = 64;
    char **result = calloc(cap, sizeof(char *));
    if (!result) return NULL;

    // Tier 1: base environ (lowest precedence).
    for (char **p = environ; *p; ++p) {
        if (!strchr(*p, '=')) continue;
        if (!env_list_set_entry(&result, &len, &cap, *p)) {
            free_string_array(result);
            return NULL;
        }
    }

#ifdef __APPLE__
    // LaunchServices/launchd starts GUI apps with a bare system PATH; include standard
    // Homebrew prefixes before extra_env so both direct argv lookup and child subprocesses
    // find installed tools while explicit --env PATH overrides still win.
    const char *inherited_path = env_list_get(result, "PATH");
    if (inherited_path == NULL || strcmp(inherited_path, "/usr/bin:/bin:/usr/sbin:/sbin") == 0) {
        if (!env_list_set_kv(
                &result, &len, &cap, "PATH",
                "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")) {
            free_string_array(result);
            return NULL;
        }
    }
#endif

    // Tier 2: defaults, overridden by extra_env.
    if (!env_list_set_kv(&result, &len, &cap, "TERM", "xterm-256color") ||
        !env_list_set_kv(&result, &len, &cap, "COLORTERM", "truecolor")) {
        free_string_array(result);
        return NULL;
    }
    if (options->extra_env) {
        for (const char *const *p = options->extra_env; *p; ++p) {
            if (!env_list_set_entry(&result, &len, &cap, *p)) {
                free_string_array(result);
                return NULL;
            }
        }
    }

    // Tier 3: reserved daemon-owned exports (highest precedence).
    const char *fork_socket_path = options->fork_socket_path;
    const char *version = options->program_version;
    if (!env_list_set_kv(
            &result, &len, &cap, "TERM_PROGRAM",
            fork_socket_path && *fork_socket_path ? "tern" : "cterm") ||
        !env_list_set_kv(
            &result, &len, &cap, "TERM_PROGRAM_VERSION",
            version && *version ? version : "0.1.0")) {
        free_string_array(result);
        return NULL;
    }

    if (options->pane_id && *options->pane_id) {
        if (!env_list_set_kv(&result, &len, &cap, "CTERM_PANE_ID", options->pane_id)) {
            free_string_array(result);
            return NULL;
        }
    } else {
        env_list_unset(result, &len, "CTERM_PANE_ID");
    }

    if (options->mux_socket_path && *options->mux_socket_path) {
        if (!env_list_set_kv(&result, &len, &cap, "CTERM_MUX_SOCKET", options->mux_socket_path)) {
            free_string_array(result);
            return NULL;
        }
    } else {
        env_list_unset(result, &len, "CTERM_MUX_SOCKET");
    }

    if (fork_socket_path && *fork_socket_path) {
        char pane[16];
        snprintf(pane, sizeof(pane), "%u", options->pane_number);
        if (!env_list_set_kv(&result, &len, &cap, "TERN_PANE_SOCKET", fork_socket_path) ||
            !env_list_set_kv(&result, &len, &cap, "TERN_PANE", pane) ||
            !env_list_set_kv(&result, &len, &cap, "PI_BROWSER_TERN", "0")) {
            free_string_array(result);
            return NULL;
        }
    } else {
        env_list_unset(result, &len, "TERN_PANE_SOCKET");
        env_list_unset(result, &len, "TERN_PANE");
        env_list_unset(result, &len, "PI_BROWSER_TERN");
    }

    result[len] = NULL;
    return result;
}

static char **copy_argv(const char *const *src) {
    size_t count = 0;
    while (src[count]) ++count;
    char **dst = calloc(count + 1, sizeof(char *));
    if (!dst) return NULL;
    for (size_t i = 0; i < count; ++i) {
        dst[i] = strdup(src[i]);
        if (!dst[i]) { free_string_array(dst); return NULL; }
    }
    dst[count] = NULL;
    return dst;
}

enum { CTERM_MAX_PATH_COMPONENTS = 1024 };

static void child_failure(int fd, int32_t stage, int error);

static char *prepare_exec_search_path(char *const *environment) {
    const char *env_path = env_list_get(environment, "PATH");
    if (env_path == NULL) {
        return strdup(_PATH_DEFPATH);
    }
    // Explicitly empty PATH="" searches only the child's current directory ("./<cmd>").
    return strdup(env_path);
}

static void exec_with_search_path(
    const char *cmd,
    const char *search_path,
    char *candidate_buf,
    size_t candidate_cap,
    char *const *prepared_argv,
    char *const *environment,
    int status_fd
) {
    if (strchr(cmd, '/') != NULL) {
        execve(cmd, prepared_argv, environment);
        child_failure(status_fd, 2, errno);
    }

    size_t cmd_len = strlen(cmd);
    int saved_errno = 0;
    const char *cursor = search_path ? search_path : "";
    bool exceeded_limit = false;
    for (size_t component = 0; ; ++component) {
        if (component >= CTERM_MAX_PATH_COMPONENTS) {
            exceeded_limit = true;
            break;
        }
        const char *colon = strchr(cursor, ':');
        size_t seg_len = colon ? (size_t)(colon - cursor) : strlen(cursor);

        size_t needed = 0;
        if (seg_len == 0) {
            needed = 2 + cmd_len + 1;
            if (needed <= candidate_cap) {
                memcpy(candidate_buf, "./", 2);
                memcpy(candidate_buf + 2, cmd, cmd_len + 1);
            }
        } else {
            bool needs_slash = cursor[seg_len - 1] != '/';
            needed = seg_len + (needs_slash ? 1 : 0) + cmd_len + 1;
            if (needed <= candidate_cap) {
                memcpy(candidate_buf, cursor, seg_len);
                size_t pos = seg_len;
                if (needs_slash) candidate_buf[pos++] = '/';
                memcpy(candidate_buf + pos, cmd, cmd_len + 1);
            }
        }

        if (needed > candidate_cap) {
            if (saved_errno == 0) saved_errno = ENAMETOOLONG;
        } else {
            execve(candidate_buf, prepared_argv, environment);
            int err = errno;
            switch (err) {
            case ENOENT:
            case ENOTDIR:
                break;
            case EACCES:
            case EISDIR:
            case ELOOP:
            case ENAMETOOLONG:
                if (saved_errno == 0) saved_errno = err;
                break;
            default:
                // Hard exec failure (e.g. ENOEXEC, E2BIG, ENOMEM, ETXTBSY): fail immediately
                // rather than silently executing a different binary later in PATH.
                child_failure(status_fd, 2, err);
            }
        }

        if (!colon) break;
        cursor = colon + 1;
    }

    if (exceeded_limit) {
        child_failure(status_fd, 2, E2BIG);
    }
    child_failure(status_fd, 2, saved_errno ? saved_errno : ENOENT);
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
    const cterm_pty_spawn_options *options,
    int *out_master_fd,
    pid_t *out_pid,
    int *out_status_fd) {
    if (!options || !out_master_fd || !out_pid || !out_status_fd) return EINVAL;
    *out_master_fd = -1; *out_pid = -1; *out_status_fd = -1;

    bool has_argv = options->command_argv != NULL;
    bool has_shell_command = options->shell_command != NULL && *options->shell_command != '\0';
    if (has_argv && has_shell_command) return EINVAL;
    if (has_argv && (!options->command_argv[0] || !*options->command_argv[0])) return EINVAL;
    if (options->strict_working_directory &&
        (!options->working_directory || !*options->working_directory)) {
        return EINVAL;
    }
    if (options->extra_env) {
        for (const char *const *p = options->extra_env; *p; ++p) {
            const char *eq = strchr(*p, '=');
            if (!eq || eq == *p) return EINVAL;
        }
    }

    struct passwd *pw = getpwuid(getuid());
    if (!pw || !pw->pw_name || !pw->pw_dir || !pw->pw_shell) return errno ?: ENOENT;
    char *username = strdup(pw->pw_name);
    char *home = strdup(pw->pw_dir);
    char *shell = strdup(*pw->pw_shell ? pw->pw_shell : _PATH_BSHELL);
    char *cwd = options->working_directory && *options->working_directory
        ? strdup(options->working_directory) : NULL;
    if (has_argv && strlen(options->command_argv[0]) >= PATH_MAX) {
        free(username); free(home); free(shell); free(cwd);
        return ENAMETOOLONG;
    }
    char **environment = make_environment(options);
    char **prepared_argv = NULL;
    char *exec_search_path = NULL;
    char *exec_candidate_buf = NULL;
    char *shell_cmd_copy = NULL;

    if (!username || !home || !shell ||
        (options->working_directory && *options->working_directory && !cwd) ||
        !environment) {
        free(username); free(home); free(shell); free(cwd);
        free_string_array(environment);
        return ENOMEM;
    }

    const char *shell_slash = strrchr(shell, '/');
    const char *shell_base = shell_slash ? shell_slash + 1 : shell;
    char login_argv0[PATH_MAX];
    if (snprintf(login_argv0, sizeof(login_argv0), "-%s", shell_base) >= (int)sizeof(login_argv0)) {
        free(username); free(home); free(shell); free(cwd);
        free_string_array(environment);
        return ENAMETOOLONG;
    }

    if (has_argv) {
        prepared_argv = copy_argv(options->command_argv);
        exec_search_path = prepare_exec_search_path(environment);
        exec_candidate_buf = malloc(PATH_MAX);
        if (!prepared_argv || !exec_search_path || !exec_candidate_buf) {
            free(username); free(home); free(shell); free(cwd);
            free_string_array(environment);
            free_string_array(prepared_argv);
            free(exec_search_path);
            free(exec_candidate_buf);
            return ENOMEM;
        }
    } else if (has_shell_command) {
        shell_cmd_copy = strdup(options->shell_command);
        if (!shell_cmd_copy) {
            free(username); free(home); free(shell); free(cwd);
            free_string_array(environment);
            return ENOMEM;
        }
    }

#ifdef __APPLE__
    char command[PATH_MAX * 2];
    bool hush = false;
    if (!has_argv && !has_shell_command) {
        if (snprintf(command, sizeof(command), "exec -l '%s'", shell) >= (int)sizeof(command)) {
            free(username); free(home); free(shell); free(cwd);
            free_string_array(environment);
            return ENAMETOOLONG;
        }
        char hush_path[PATH_MAX];
        if (snprintf(hush_path, sizeof(hush_path), "%s/.hushlogin", home) < (int)sizeof(hush_path)) {
            hush = access(hush_path, F_OK) == 0;
        }
    }
#endif

    int status_pipe[2];
    if (pipe(status_pipe) < 0) {
        int error = errno;
        free(username); free(home); free(shell); free(cwd);
        free_string_array(environment);
        free_string_array(prepared_argv);
        free(exec_search_path);
        free(exec_candidate_buf);
        free(shell_cmd_copy);
        return error;
    }
    fcntl(status_pipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(status_pipe[1], F_SETFD, FD_CLOEXEC);

    struct winsize size = {
        .ws_row = options->rows ?: 24,
        .ws_col = options->columns ?: 80,
        .ws_xpixel = options->pixel_width,
        .ws_ypixel = options->pixel_height,
    };
    bool strict_cwd = options->strict_working_directory;
    int master = -1;
    pid_t pid = forkpty(&master, NULL, NULL, &size);
    if (pid < 0) {
        int error = errno;
        close(status_pipe[0]); close(status_pipe[1]);
        free(username); free(home); free(shell); free(cwd);
        free_string_array(environment);
        free_string_array(prepared_argv);
        free(exec_search_path);
        free(exec_candidate_buf);
        free(shell_cmd_copy);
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
        if (strict_cwd) {
            if (!cwd || chdir(cwd) < 0) {
                child_failure(status_pipe[1], 1, cwd ? errno : EINVAL);
            }
        } else if ((!cwd || chdir(cwd) < 0) && chdir(home) < 0 && chdir("/") < 0) {
            child_failure(status_pipe[1], 1, errno);
        }

        if (has_argv) {
            exec_with_search_path(
                prepared_argv[0],
                exec_search_path,
                exec_candidate_buf,
                PATH_MAX,
                prepared_argv,
                environment,
                status_pipe[1]
            );
        } else if (has_shell_command) {
            char *argv[4];
            argv[0] = login_argv0;
            argv[1] = "-c";
            argv[2] = shell_cmd_copy;
            argv[3] = NULL;
            execve(shell, argv, environment);
            child_failure(status_pipe[1], 2, errno);
        } else {
#ifdef __APPLE__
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
#else
            char *argv[2];
            argv[0] = login_argv0;
            argv[1] = NULL;
            execve(shell, argv, environment);
#endif
            child_failure(status_pipe[1], 2, errno);
        }
    }

    close(status_pipe[1]);
    int error = set_nonblocking_cloexec(master);
    if (!error) error = set_nonblocking_cloexec(status_pipe[0]);
    free(username); free(home); free(shell); free(cwd);
    free_string_array(environment);
    free_string_array(prepared_argv);
    free(exec_search_path);
    free(exec_candidate_buf);
    free(shell_cmd_copy);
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

// A password prompt reads a line with echo off; raw-mode TUIs also clear
// ECHO but clear ICANON too, and must not trigger secure input.
int cterm_pty_password_input(int master_fd, bool *out_password) {
    if (!out_password) return EINVAL;
    struct termios value;
    if (tcgetattr(master_fd, &value) < 0) return errno;
    *out_password = (value.c_lflag & ICANON) != 0 && (value.c_lflag & ECHO) == 0;
    return 0;
}

int cterm_pty_echo_enabled(int master_fd, bool *out_echo) {
    if (!out_echo) return EINVAL;
    struct termios value;
    if (tcgetattr(master_fd, &value) < 0) return errno;
    *out_echo = (value.c_lflag & ECHO) != 0;
    return 0;
}

int cterm_pty_wait(pid_t pid, int32_t *out_status, bool *out_exited) {
    if (pid <= 0 || !out_status || !out_exited) return EINVAL;
    int status = 0;
    pid_t result;
    do {
        result = waitpid(pid, &status, WNOHANG);
    } while (result < 0 && errno == EINTR);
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

int cterm_proc_info(
    pid_t pid,
    char *exe_buf,
    size_t exe_size,
    char *cwd_buf,
    size_t cwd_size
) {
    if (exe_buf && exe_size > 0) exe_buf[0] = '\0';
    if (cwd_buf && cwd_size > 0) cwd_buf[0] = '\0';
    if (pid <= 0) return EINVAL;
#ifdef __APPLE__
    if (exe_buf && exe_size > 0) {
        char path[PROC_PIDPATHINFO_MAXSIZE];
        int count = proc_pidpath(pid, path, sizeof(path));
        if (count > 0) {
            path[count < (int)sizeof(path) ? count : (int)sizeof(path) - 1] = '\0';
            const char *slash = strrchr(path, '/');
            const char *base = slash ? slash + 1 : path;
            if (base[0] == '-') ++base;
            snprintf(exe_buf, exe_size, "%s", base);
        }
    }
    if (cwd_buf && cwd_size > 0) {
        struct proc_vnodepathinfo vnode;
        int bytes = (int)sizeof(vnode);
        if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, bytes) == bytes) {
            snprintf(cwd_buf, cwd_size, "%s", vnode.pvi_cdir.vip_path);
        }
    }
#else
    if (exe_buf && exe_size > 0) {
        char link_path[64];
        char target[PATH_MAX];
        snprintf(link_path, sizeof(link_path), "/proc/%d/exe", (int)pid);
        ssize_t n = readlink(link_path, target, sizeof(target) - 1);
        if (n > 0) {
            target[n] = '\0';
            const char *slash = strrchr(target, '/');
            const char *base = slash ? slash + 1 : target;
            if (base[0] == '-') ++base;
            snprintf(exe_buf, exe_size, "%s", base);
        } else {
            snprintf(link_path, sizeof(link_path), "/proc/%d/comm", (int)pid);
            int fd = open(link_path, O_RDONLY | O_CLOEXEC);
            if (fd >= 0) {
                ssize_t r = read(fd, target, sizeof(target) - 1);
                close(fd);
                if (r > 0) {
                    while (r > 0 && (target[r - 1] == '\n' || target[r - 1] == '\r')) --r;
                    target[r] = '\0';
                    snprintf(exe_buf, exe_size, "%s", target);
                }
            }
        }
    }
    if (cwd_buf && cwd_size > 0) {
        char link_path[64];
        char target[PATH_MAX];
        snprintf(link_path, sizeof(link_path), "/proc/%d/cwd", (int)pid);
        ssize_t n = readlink(link_path, target, sizeof(target) - 1);
        if (n > 0) {
            target[n] = '\0';
            snprintf(cwd_buf, cwd_size, "%s", target);
        }
    }
#endif
    return 0;
}

static int spawn_detached_argv(
    const char *executable_path,
    char *const argv[],
    bool double_fork_linux,
    pid_t *out_pid
) {
    if (!executable_path || !out_pid) return EINVAL;
#ifdef __APPLE__
    (void)double_fork_linux;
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
    pid_t child = 0;
    result = posix_spawn(&child, executable_path, &actions, &attrs, argv, environ);
    if (result == 0) *out_pid = child;
done:
    if (null_fd >= 0) close(null_fd);
    posix_spawnattr_destroy(&attrs);
    posix_spawn_file_actions_destroy(&actions);
    return result;
#else
    pid_t child = fork();
    if (child < 0) return errno;
    if (child == 0) {
        (void)setsid();
        signal(SIGHUP, SIG_IGN);
        if (double_fork_linux) {
            pid_t grandchild = fork();
            if (grandchild < 0) _exit(127);
            if (grandchild > 0) _exit(0);
        }
        int null_fd = open(_PATH_DEVNULL, O_RDWR);
        if (null_fd >= 0) {
            dup2(null_fd, STDIN_FILENO);
            dup2(null_fd, STDOUT_FILENO);
            dup2(null_fd, STDERR_FILENO);
            if (null_fd > 2) close(null_fd);
        }
        long max_fd = sysconf(_SC_OPEN_MAX);
        if (max_fd < 0 || max_fd > 4096) max_fd = 4096;
        for (int fd = 3; fd < (int)max_fd; ++fd) close(fd);
        execv(executable_path, argv);
        _exit(127);
    }
    if (double_fork_linux) {
        while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
        *out_pid = 0;
    } else {
        *out_pid = child;
    }
    return 0;
#endif
}

int cterm_spawn_detached_mux(
    const char *executable_path,
    pid_t *out_pid
) {
    return cterm_spawn_detached_mux_socket(executable_path, NULL, out_pid);
}

int cterm_spawn_detached_mux_socket(
    const char *executable_path,
    const char *socket_path,
    pid_t *out_pid
) {
    if (!executable_path || !out_pid) return EINVAL;
    char *argv[6];
    size_t a = 0;
    argv[a++] = (char *)executable_path;
    argv[a++] = "serve";
    argv[a++] = "--auto-started";
    if (socket_path && *socket_path) {
        argv[a++] = "--socket";
        argv[a++] = (char *)socket_path;
    }
    argv[a] = NULL;
    return spawn_detached_argv(executable_path, argv, false, out_pid);
}

int cterm_spawn_detached_mux_holder(
    const char *executable_path,
    const char *socket_path,
    pid_t *out_pid
) {
    if (!executable_path || !socket_path || !*socket_path || !out_pid) return EINVAL;
    char *argv[5];
    argv[0] = (char *)executable_path;
    argv[1] = "hold";
    argv[2] = "--socket";
    argv[3] = (char *)socket_path;
    argv[4] = NULL;
    return spawn_detached_argv(executable_path, argv, true, out_pid);
}

pid_t cterm_socket_peer_pid(int sock_fd) {
#ifdef __APPLE__
    pid_t pid = 0;
    socklen_t length = sizeof(pid);
    if (getsockopt(sock_fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) != 0) return -1;
    return pid;
#else
    struct ucred cred;
    socklen_t length = sizeof(cred);
    if (getsockopt(sock_fd, SOL_SOCKET, SO_PEERCRED, &cred, &length) != 0) return -1;
    return cred.pid;
#endif
}

uid_t cterm_socket_peer_uid(int sock_fd, int *out_err) {
#ifdef __APPLE__
    uid_t euid = 0;
    gid_t egid = 0;
    if (getpeereid(sock_fd, &euid, &egid) != 0) {
        if (out_err) *out_err = errno;
        return (uid_t)-1;
    }
    if (out_err) *out_err = 0;
    return euid;
#else
    struct ucred cred;
    socklen_t length = sizeof(cred);
    if (getsockopt(sock_fd, SOL_SOCKET, SO_PEERCRED, &cred, &length) != 0) {
        if (out_err) *out_err = errno;
        return (uid_t)-1;
    }
    if (out_err) *out_err = 0;
    return cred.uid;
#endif
}

ssize_t cterm_socket_send_with_fd(int sock_fd, const void *buf, size_t len, int fd_to_send) {
    int flags = 0;
#ifdef MSG_NOSIGNAL
    flags |= MSG_NOSIGNAL;
#endif
    if (fd_to_send < 0) {
        return send(sock_fd, buf, len, flags);
    }
    if (!buf || len == 0) {
        errno = EINVAL;
        return -1;
    }
    struct iovec iov;
    iov.iov_base = (void *)buf;
    iov.iov_len = len;

    union {
        char buf[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } control;
    memset(&control, 0, sizeof(control));

    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.buf;
    msg.msg_controllen = sizeof(control.buf);

    struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
    cmsg->cmsg_level = SOL_SOCKET;
    cmsg->cmsg_type = SCM_RIGHTS;
    cmsg->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cmsg), &fd_to_send, sizeof(int));
    msg.msg_controllen = CMSG_SPACE(sizeof(int));

    return sendmsg(sock_fd, &msg, flags);
}

ssize_t cterm_socket_recv_with_fds(
    int sock_fd,
    void *buf,
    size_t len,
    int *out_fds,
    size_t max_fds,
    size_t *out_fd_count
) {
    if (out_fd_count) *out_fd_count = 0;
    if (!buf || len == 0) {
        errno = EINVAL;
        return -1;
    }
    struct iovec iov;
    iov.iov_base = buf;
    iov.iov_len = len;

    enum { CONTROL_MAX_FDS = 8 };
    union {
        char buf[CMSG_SPACE(sizeof(int) * CONTROL_MAX_FDS)];
        struct cmsghdr align;
    } control;
    memset(&control, 0, sizeof(control));

    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.buf;
    msg.msg_controllen = sizeof(control.buf);

    int flags = 0;
#ifdef MSG_CMSG_CLOEXEC
    flags |= MSG_CMSG_CLOEXEC;
#endif
    ssize_t received = recvmsg(sock_fd, &msg, flags);
    if (received < 0) return -1;

    int extracted[CONTROL_MAX_FDS * 2];
    size_t count = 0;
    bool overflowed = (msg.msg_flags & MSG_CTRUNC) != 0;

    for (struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
         cmsg != NULL;
         cmsg = CMSG_NXTHDR(&msg, cmsg)) {
        if (cmsg->cmsg_level != SOL_SOCKET || cmsg->cmsg_type != SCM_RIGHTS) {
            continue;
        }
        if (cmsg->cmsg_len < CMSG_LEN(0)) continue;
        size_t data_len = cmsg->cmsg_len - CMSG_LEN(0);
        size_t fd_count = data_len / sizeof(int);
        const unsigned char *data = CMSG_DATA(cmsg);
        for (size_t i = 0; i < fd_count; ++i) {
            int fd = -1;
            memcpy(&fd, data + i * sizeof(int), sizeof(int));
            if (fd < 0) continue;
#ifndef MSG_CMSG_CLOEXEC
            int fd_flags = fcntl(fd, F_GETFD);
            if (fd_flags >= 0) (void)fcntl(fd, F_SETFD, fd_flags | FD_CLOEXEC);
#endif
            if (count < sizeof(extracted) / sizeof(extracted[0])) {
                extracted[count++] = fd;
            } else {
                close(fd);
                overflowed = true;
            }
        }
    }

    if (overflowed || count > max_fds || (count > 0 && !out_fds)) {
        for (size_t i = 0; i < count; ++i) close(extracted[i]);
        if (out_fd_count) *out_fd_count = 0;
        errno = EMSGSIZE;
        return -1;
    }

    for (size_t i = 0; i < count; ++i) {
        out_fds[i] = extracted[i];
    }
    if (out_fd_count) *out_fd_count = count;
    return received;
}

int cterm_proxy_stdio_to_socket(int sock_fd) {
    if (sock_fd < 0) return EINVAL;
    (void)set_nonblocking_cloexec(sock_fd);
    int flags_in = fcntl(STDIN_FILENO, F_GETFL);
    if (flags_in >= 0) (void)fcntl(STDIN_FILENO, F_SETFL, flags_in | O_NONBLOCK);
    int flags_out = fcntl(STDOUT_FILENO, F_GETFL);
    if (flags_out >= 0) (void)fcntl(STDOUT_FILENO, F_SETFL, flags_out | O_NONBLOCK);
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(sock_fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    enum { BUF_CAP = 65536 };
    uint8_t *to_sock = malloc(BUF_CAP);
    uint8_t *to_out = malloc(BUF_CAP);
    if (!to_sock || !to_out) { free(to_sock); free(to_out); return ENOMEM; }

    size_t to_sock_head = 0, to_sock_tail = 0;
    size_t to_out_head = 0, to_out_tail = 0;
    bool stdin_eof = false;
    bool sock_eof = false;
    bool sock_shutdown_wr = false;
    int exit_err = 0;

    while (!(sock_eof && to_out_head == to_out_tail)) {
        struct pollfd fds[3];
        fds[0].fd = (!stdin_eof && to_sock_tail < BUF_CAP) ? STDIN_FILENO : -1;
        fds[0].events = POLLIN;
        fds[0].revents = 0;

        fds[1].fd = sock_fd;
        fds[1].events = 0;
        if (!sock_eof && to_out_tail < BUF_CAP) fds[1].events |= POLLIN;
        if (to_sock_head < to_sock_tail) fds[1].events |= POLLOUT;
        fds[1].revents = 0;

        fds[2].fd = (to_out_head < to_out_tail) ? STDOUT_FILENO : -1;
        fds[2].events = POLLOUT;
        fds[2].revents = 0;

        int ready = poll(fds, 3, -1);
        if (ready < 0) {
            if (errno == EINTR) continue;
            exit_err = errno;
            break;
        }

        if (fds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            if (to_sock_head == to_sock_tail) { to_sock_head = 0; to_sock_tail = 0; }
            ssize_t n = read(STDIN_FILENO, to_sock + to_sock_tail, BUF_CAP - to_sock_tail);
            if (n > 0) {
                to_sock_tail += (size_t)n;
            } else if (n == 0) {
                stdin_eof = true;
            } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                stdin_eof = true;
            }
        }

        if (to_sock_head < to_sock_tail && (fds[1].revents & POLLOUT || to_sock_tail > 0)) {
            int send_flags = 0;
#ifdef MSG_NOSIGNAL
            send_flags = MSG_NOSIGNAL;
#endif
            ssize_t n = send(sock_fd, to_sock + to_sock_head, to_sock_tail - to_sock_head, send_flags);
            if (n > 0) {
                to_sock_head += (size_t)n;
                if (to_sock_head == to_sock_tail) { to_sock_head = 0; to_sock_tail = 0; }
            } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                exit_err = errno;
                break;
            }
        }

        if (stdin_eof && to_sock_head == to_sock_tail && !sock_shutdown_wr) {
            (void)shutdown(sock_fd, SHUT_WR);
            sock_shutdown_wr = true;
        }

        if (fds[1].revents & (POLLIN | POLLHUP | POLLERR)) {
            if (to_out_head == to_out_tail) { to_out_head = 0; to_out_tail = 0; }
            ssize_t n = recv(sock_fd, to_out + to_out_tail, BUF_CAP - to_out_tail, 0);
            if (n > 0) {
                to_out_tail += (size_t)n;
            } else if (n == 0) {
                sock_eof = true;
            } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                sock_eof = true;
            }
        }

        if (to_out_head < to_out_tail) {
            ssize_t n = write(STDOUT_FILENO, to_out + to_out_head, to_out_tail - to_out_head);
            if (n > 0) {
                to_out_head += (size_t)n;
                if (to_out_head == to_out_tail) { to_out_head = 0; to_out_tail = 0; }
            } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                exit_err = errno;
                break;
            }
        }
    }

    free(to_sock);
    free(to_out);
    return exit_err;
}

int cterm_spawn_ssh_proxy(
    const char *host,
    const char *remote_command,
    int *out_socket_fd,
    int *out_stderr_fd,
    pid_t *out_pid
) {
    if (!host || !*host || !remote_command || !*remote_command || !out_socket_fd || !out_stderr_fd || !out_pid) {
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
    char *const argv[] = {
        "/usr/bin/ssh",
        "-T",
        "-o", "BatchMode=yes",
        "-o", "ClearAllForwardings=yes",
        "-o", "ConnectTimeout=15",
        "-o", "ServerAliveInterval=15",
        "-o", "ServerAliveCountMax=3",
        "--",
        (char *)host,
        (char *)remote_command,
        NULL
    };
    pid_t child = 0;
    if (!result) {
        result = posix_spawn(&child, "/usr/bin/ssh", &actions, &attrs, argv, environ);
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
