#ifndef CTERM_MUX_PROCESS_H
#define CTERM_MUX_PROCESS_H

#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int32_t stage;
    int32_t error;
} cterm_spawn_error;

typedef struct {
    uint16_t rows;
    uint16_t columns;
    uint16_t pixel_width;
    uint16_t pixel_height;
    const char *working_directory;
    bool strict_working_directory;
    const char *program_version;
    const char *fork_socket_path;
    uint32_t pane_number;
    const char *pane_id;
    const char *mux_socket_path;
    const char *const *command_argv;
    const char *shell_command;
    const char *const *extra_env;
} cterm_pty_spawn_options;

int cterm_pty_spawn(
    const cterm_pty_spawn_options *options,
    int *out_master_fd,
    pid_t *out_pid,
    int *out_status_fd);
int cterm_pty_resize(int master_fd, uint16_t rows, uint16_t columns,
                     uint16_t pixel_width, uint16_t pixel_height);
pid_t cterm_pty_foreground_pid(int master_fd);
int cterm_pty_password_input(int master_fd, bool *out_password);
int cterm_pty_echo_enabled(int master_fd, bool *out_echo);
int cterm_pty_wait(pid_t pid, int32_t *out_status, bool *out_exited);
int cterm_pty_terminate(pid_t pid);
int cterm_proc_info(
    pid_t pid,
    char *exe_buf,
    size_t exe_size,
    char *cwd_buf,
    size_t cwd_size
);
int cterm_spawn_detached_mux(
    const char *executable_path,
    pid_t *out_pid
);
int cterm_spawn_detached_mux_socket(
    const char *executable_path,
    const char *socket_path,
    pid_t *out_pid
);
int cterm_proxy_stdio_to_socket(int sock_fd);
/// PID of the process on the other end of a connected Unix socket, or -1 with errno set.
pid_t cterm_socket_peer_pid(int sock_fd);
int cterm_spawn_ssh_proxy(
    const char *host,
    const char *remote_command,
    int *out_socket_fd,
    int *out_stderr_fd,
    pid_t *out_pid
);

#ifdef __cplusplus
}
#endif

#endif
