#ifndef CTERM_MUX_STDIO_PROXY_H
#define CTERM_MUX_STDIO_PROXY_H

#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Spawns `argv[0]` (an absolute path; `argv` is NULL-terminated) with its stdin and stdout on
/// one end of a Unix socketpair and its stderr on a pipe, as the mux transport to a helper such as
/// `cterm-net dial`. On success returns 0 with the parent's ends (nonblocking, close-on-exec) and
/// the child's PID; otherwise returns an errno and leaves the outputs at -1.
int cterm_spawn_stdio_proxy(
    const char *const argv[],
    int *out_socket_fd,
    int *out_stderr_fd,
    pid_t *out_pid
);

/// Spawns `argv[0]` (an absolute path; `argv` is NULL-terminated) detached in its own process
/// group with stdin/stdout/stderr redirected to `/dev/null` and macOS TCC/lifecycle
/// responsibility disclaimed so it survives app exit. On success returns 0 and writes the child's
/// PID to `*out_pid`; otherwise returns an errno and leaves `*out_pid` at -1.
int cterm_spawn_detached_argv(
    const char *const argv[],
    pid_t *out_pid
);

/// Reads the TTY window dimensions (rows, columns) for `fd` via `TIOCGWINSZ`.
/// Returns 0 on success, or an errno if `fd` is not a TTY or `ioctl` fails.
int cterm_tty_winsize(int fd, uint16_t *out_rows, uint16_t *out_columns);

#ifdef __cplusplus
}
#endif

#endif
