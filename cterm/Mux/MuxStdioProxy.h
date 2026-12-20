#ifndef CTERM_MUX_STDIO_PROXY_H
#define CTERM_MUX_STDIO_PROXY_H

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

#ifdef __cplusplus
}
#endif

#endif
