#ifndef CTERM_NET_H
#define CTERM_NET_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CTERM_NET_OK 0
#define CTERM_NET_ERR_INVALID 1
#define CTERM_NET_ERR_DENIED 2
#define CTERM_NET_ERR_UNREACHABLE 3
#define CTERM_NET_ERR_CANCELLED 4
#define CTERM_NET_ERR_IO 5

int32_t cterm_net_node_id(
    const char *state_dir,
    char **out_id,
    char **out_err
);

int32_t cterm_net_start_status(
    const char *state_dir,
    int32_t refresh,
    uint64_t timeout_ms,
    uint64_t *out_op_id,
    char **out_err
);

int32_t cterm_net_start_join(
    const char *state_dir,
    const char *code,
    const char *label,
    int32_t serves,
    uint64_t *out_op_id,
    char **out_err
);

int32_t cterm_net_wait_op(
    uint64_t op_id,
    char **out_json,
    char **out_err
);

int32_t cterm_net_start_dial(
    const char *state_dir,
    const char *host_id,
    const char *addrs_json,
    uint64_t timeout_ms,
    int32_t *out_fd,
    uint64_t *out_handle_id,
    char **out_err
);

int32_t cterm_net_dial_take_error(
    uint64_t handle_id,
    int32_t *out_code,
    char **out_err
);

void cterm_net_cancel_op(uint64_t op_id);

void cterm_net_string_free(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* CTERM_NET_H */
