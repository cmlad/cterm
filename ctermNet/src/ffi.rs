//! C ABI bridge for embedding `cterm-net` in-process on iOS (`CtermNet.xcframework`).
//!
//! Every async operation (`status`, `join`, `dial`) allocates and registers its handle in `OPS`
//! before returning so cancellation has a single owner with no pointer races.

use std::{
    collections::HashMap,
    ffi::{CStr, CString, c_char},
    net::SocketAddr,
    os::unix::{
        io::FromRawFd,
        net::UnixStream as StdUnixStream,
    },
    sync::{
        Arc, LazyLock, Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use iroh::EndpointId;
use tokio::{
    runtime::Runtime,
    sync::oneshot,
    task::AbortHandle,
};

use crate::{
    control::{ControlClient, ControlError},
    dial::{self, DialError},
    pair,
    state::StateDir,
    swarm,
};

pub const CTERM_NET_OK: i32 = 0;
pub const CTERM_NET_ERR_INVALID: i32 = 1;
pub const CTERM_NET_ERR_DENIED: i32 = 2;
pub const CTERM_NET_ERR_UNREACHABLE: i32 = 3;
pub const CTERM_NET_ERR_CANCELLED: i32 = 4;
pub const CTERM_NET_ERR_IO: i32 = 5;

enum OpOutcome {
    Json(String),
    Err(i32, String),
}

struct OpSlot {
    abort: AbortHandle,
    receiver: Option<oneshot::Receiver<OpOutcome>>,
    dial_error: Arc<Mutex<Option<(i32, String)>>>,
    is_dial: bool,
}

struct AbortOnDrop(AbortHandle);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

static RUNTIME: OnceLock<Runtime> = OnceLock::new();
static OPS: LazyLock<Mutex<HashMap<u64, OpSlot>>> = LazyLock::new(|| Mutex::new(HashMap::new()));
static NEXT_OP_ID: AtomicU64 = AtomicU64::new(1);

fn runtime() -> Result<&'static Runtime, String> {
    if let Some(rt) = RUNTIME.get() {
        return Ok(rt);
    }
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .thread_name("cterm-net-ffi")
        .build()
        .map_err(|e| format!("failed to initialize tokio runtime: {e}"))?;
    let _ = RUNTIME.set(rt);
    Ok(RUNTIME.get().expect("runtime initialized"))
}

fn ops() -> &'static Mutex<HashMap<u64, OpSlot>> {
    &OPS
}

fn next_op_id() -> u64 {
    NEXT_OP_ID.fetch_add(1, Ordering::Relaxed)
}

unsafe fn read_cstr(ptr: *const c_char, name: &str) -> Result<String, String> {
    if ptr.is_null() {
        return Err(format!("{name} is null"));
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map(|s| s.to_owned())
        .map_err(|e| format!("{name} is not valid UTF-8: {e}"))
}

unsafe fn write_out_string(slot: *mut *mut c_char, value: &str) {
    if slot.is_null() {
        return;
    }
    let sanitized = value.replace('\0', " ");
    let ptr = CString::new(sanitized)
        .map(CString::into_raw)
        .unwrap_or(std::ptr::null_mut());
    unsafe {
        *slot = ptr;
    }
}

unsafe fn clear_out_string(slot: *mut *mut c_char) {
    if !slot.is_null() {
        unsafe {
            *slot = std::ptr::null_mut();
        }
    }
}

fn configure_socket_fd(fd: i32) -> Result<(), String> {
    unsafe {
        let fd_flags = libc::fcntl(fd, libc::F_GETFD);
        if fd_flags < 0 || libc::fcntl(fd, libc::F_SETFD, fd_flags | libc::FD_CLOEXEC) < 0 {
            return Err(format!("fcntl(FD_CLOEXEC): {}", std::io::Error::last_os_error()));
        }
        let fl_flags = libc::fcntl(fd, libc::F_GETFL);
        if fl_flags < 0 || libc::fcntl(fd, libc::F_SETFL, fl_flags | libc::O_NONBLOCK) < 0 {
            return Err(format!("fcntl(O_NONBLOCK): {}", std::io::Error::last_os_error()));
        }
        #[cfg(any(target_os = "macos", target_os = "ios"))]
        {
            let one: libc::c_int = 1;
            if libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_NOSIGPIPE,
                (&one as *const libc::c_int).cast(),
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            ) < 0
            {
                return Err(format!("setsockopt(SO_NOSIGPIPE): {}", std::io::Error::last_os_error()));
            }
        }
    }
    Ok(())
}

fn register_async_op<F>(fut: F) -> Result<u64, String>
where
    F: Future<Output = OpOutcome> + Send + 'static,
{
    let rt = runtime()?;
    let (tx, rx) = oneshot::channel();
    let op_id = next_op_id();
    let mut table = ops().lock().expect("ops mutex");
    let handle = rt.spawn(async move {
        let outcome = fut.await;
        let _ = tx.send(outcome);
    });
    table.insert(
        op_id,
        OpSlot {
            abort: handle.abort_handle(),
            receiver: Some(rx),
            dial_error: Arc::new(Mutex::new(None)),
            is_dial: false,
        },
    );
    Ok(op_id)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cterm_net_node_id(
    state_dir: *const c_char,
    out_id: *mut *mut c_char,
    out_err: *mut *mut c_char,
) -> i32 {
    unsafe {
        clear_out_string(out_id);
        clear_out_string(out_err);
    }
    let dir = match unsafe { read_cstr(state_dir, "state_dir") } {
        Ok(d) => d,
        Err(msg) => {
            unsafe { write_out_string(out_err, &msg) };
            return CTERM_NET_ERR_INVALID;
        }
    };
    let state = match StateDir::open(&dir) {
        Ok(s) => s,
        Err(e) => {
            unsafe { write_out_string(out_err, &format!("{e:#}")) };
            return CTERM_NET_ERR_IO;
        }
    };
    match state.node_key() {
        Ok(key) => {
            unsafe { write_out_string(out_id, &key.public().to_string()) };
            CTERM_NET_OK
        }
        Err(e) => {
            unsafe { write_out_string(out_err, &format!("{e:#}")) };
            CTERM_NET_ERR_IO
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cterm_net_start_status(
    state_dir: *const c_char,
    refresh: i32,
    timeout_ms: u64,
    out_op_id: *mut u64,
    out_err: *mut *mut c_char,
) -> i32 {
    unsafe { clear_out_string(out_err) };
    if out_op_id.is_null() {
        unsafe { write_out_string(out_err, "out_op_id is null") };
        return CTERM_NET_ERR_INVALID;
    }
    let dir = match unsafe { read_cstr(state_dir, "state_dir") } {
        Ok(d) => d,
        Err(msg) => {
            unsafe { write_out_string(out_err, &msg) };
            return CTERM_NET_ERR_INVALID;
        }
    };
    let timeout = Duration::from_millis(timeout_ms.max(100));
    let do_refresh = refresh != 0;

    let op_id = match register_async_op(async move {
        let state = match StateDir::open(&dir) {
            Ok(s) => s,
            Err(e) => return OpOutcome::Err(CTERM_NET_ERR_IO, format!("{e:#}")),
        };
        let local = match swarm::load_state_swarm(&state) {
            Ok(Some(v)) => v,
            Ok(None) => return OpOutcome::Json(r#"{"enabled":false}"#.to_string()),
            Err(e) => return OpOutcome::Err(CTERM_NET_ERR_IO, format!("{e:#}")),
        };
        let (verified, stale) = if do_refresh {
            let client = match ControlClient::from_swarm(&state, &local) {
                Ok(c) => c,
                Err(e) => return OpOutcome::Err(CTERM_NET_ERR_IO, format!("{e:#}")),
            };
            match client.pull(&state, timeout).await {
                Ok(v) => (v, false),
                Err(ControlError::Revoked(msg)) => {
                    return OpOutcome::Err(CTERM_NET_ERR_DENIED, msg);
                }
                Err(_) => (local, true),
            }
        } else {
            (local, false)
        };
        let self_id = match state.node_key() {
            Ok(k) => k.public(),
            Err(e) => return OpOutcome::Err(CTERM_NET_ERR_IO, format!("{e:#}")),
        };
        if !verified.is_member(&self_id) {
            return OpOutcome::Err(
                CTERM_NET_ERR_DENIED,
                "this device has been revoked from the swarm".to_string(),
            );
        }
        match swarm::status_json(&state, &verified, stale) {
            Ok(val) => OpOutcome::Json(val.to_string()),
            Err(e) => OpOutcome::Err(CTERM_NET_ERR_IO, format!("{e:#}")),
        }
    }) {
        Ok(id) => id,
        Err(msg) => {
            unsafe { write_out_string(out_err, &msg) };
            return CTERM_NET_ERR_IO;
        }
    };

    unsafe { *out_op_id = op_id };
    CTERM_NET_OK
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cterm_net_start_join(
    state_dir: *const c_char,
    code: *const c_char,
    label: *const c_char,
    serves: i32,
    out_op_id: *mut u64,
    out_err: *mut *mut c_char,
) -> i32 {
    unsafe { clear_out_string(out_err) };
    if out_op_id.is_null() {
        unsafe { write_out_string(out_err, "out_op_id is null") };
        return CTERM_NET_ERR_INVALID;
    }
    let dir = match unsafe { read_cstr(state_dir, "state_dir") } {
        Ok(d) => d,
        Err(msg) => {
            unsafe { write_out_string(out_err, &msg) };
            return CTERM_NET_ERR_INVALID;
        }
    };
    let code_str = match unsafe { read_cstr(code, "code") } {
        Ok(s) => s,
        Err(msg) => {
            unsafe { write_out_string(out_err, &msg) };
            return CTERM_NET_ERR_INVALID;
        }
    };
    let label_str = match unsafe { read_cstr(label, "label") } {
        Ok(s) => s,
        Err(msg) => {
            unsafe { write_out_string(out_err, &msg) };
            return CTERM_NET_ERR_INVALID;
        }
    };
    let parsed = match pair::PairingCode::decode(&code_str) {
        Ok(p) => p,
        Err(e) => {
            unsafe { write_out_string(out_err, &format!("{e:#}")) };
            return CTERM_NET_ERR_INVALID;
        }
    };
    let serves_flag = serves != 0;

    let op_id = match register_async_op(async move {
        let state = match StateDir::open(&dir) {
            Ok(s) => Arc::new(s),
            Err(e) => return OpOutcome::Err(CTERM_NET_ERR_IO, format!("{e:#}")),
        };
        match pair::join(state.clone(), &parsed, &label_str, serves_flag, None).await {
            Ok(Some(verified)) => match swarm::status_json(&state, &verified, false) {
                Ok(val) => OpOutcome::Json(val.to_string()),
                Err(e) => OpOutcome::Err(CTERM_NET_ERR_IO, format!("{e:#}")),
            },
            Ok(None) => OpOutcome::Err(
                CTERM_NET_ERR_DENIED,
                "join request was denied or expired".to_string(),
            ),
            Err(e) => OpOutcome::Err(CTERM_NET_ERR_UNREACHABLE, format!("{e:#}")),
        }
    }) {
        Ok(id) => id,
        Err(msg) => {
            unsafe { write_out_string(out_err, &msg) };
            return CTERM_NET_ERR_IO;
        }
    };

    unsafe { *out_op_id = op_id };
    CTERM_NET_OK
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cterm_net_wait_op(
    op_id: u64,
    out_json: *mut *mut c_char,
    out_err: *mut *mut c_char,
) -> i32 {
    unsafe {
        clear_out_string(out_json);
        clear_out_string(out_err);
    }
    let rx = {
        let mut table = ops().lock().expect("ops mutex");
        match table.get_mut(&op_id) {
            Some(slot) => slot.receiver.take(),
            None => return CTERM_NET_ERR_CANCELLED,
        }
    };
    let Some(rx) = rx else {
        unsafe { write_out_string(out_err, "operation already awaited or invalid") };
        return CTERM_NET_ERR_INVALID;
    };
    let outcome = rx.blocking_recv();
    {
        let mut table = ops().lock().expect("ops mutex");
        table.remove(&op_id);
    }
    match outcome {
        Ok(OpOutcome::Json(json)) => {
            unsafe { write_out_string(out_json, &json) };
            CTERM_NET_OK
        }
        Ok(OpOutcome::Err(code, msg)) => {
            unsafe { write_out_string(out_err, &msg) };
            code
        }
        Err(_) => {
            unsafe { write_out_string(out_err, "operation cancelled") };
            CTERM_NET_ERR_CANCELLED
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cterm_net_start_dial(
    state_dir: *const c_char,
    host_id: *const c_char,
    addrs_json: *const c_char,
    timeout_ms: u64,
    out_fd: *mut i32,
    out_handle_id: *mut u64,
    out_err: *mut *mut c_char,
) -> i32 {
    unsafe { clear_out_string(out_err) };
    if out_fd.is_null() || out_handle_id.is_null() {
        unsafe { write_out_string(out_err, "out_fd or out_handle_id is null") };
        return CTERM_NET_ERR_INVALID;
    }
    let dir = match unsafe { read_cstr(state_dir, "state_dir") } {
        Ok(d) => d,
        Err(msg) => {
            unsafe { write_out_string(out_err, &msg) };
            return CTERM_NET_ERR_INVALID;
        }
    };
    let host_str = match unsafe { read_cstr(host_id, "host_id") } {
        Ok(s) => s,
        Err(msg) => {
            unsafe { write_out_string(out_err, &msg) };
            return CTERM_NET_ERR_INVALID;
        }
    };
    let host: EndpointId = match host_str.parse() {
        Ok(id) => id,
        Err(e) => {
            unsafe { write_out_string(out_err, &format!("invalid host_id: {e}")) };
            return CTERM_NET_ERR_INVALID;
        }
    };
    let addrs: Vec<SocketAddr> = if addrs_json.is_null() {
        Vec::new()
    } else {
        let raw = match unsafe { read_cstr(addrs_json, "addrs_json") } {
            Ok(s) => s,
            Err(msg) => {
                unsafe { write_out_string(out_err, &msg) };
                return CTERM_NET_ERR_INVALID;
            }
        };
        if raw.trim().is_empty() {
            Vec::new()
        } else {
            let strings: Vec<String> = match serde_json::from_str(&raw) {
                Ok(v) => v,
                Err(e) => {
                    unsafe { write_out_string(out_err, &format!("invalid addrs_json: {e}")) };
                    return CTERM_NET_ERR_INVALID;
                }
            };
            let mut parsed = Vec::with_capacity(strings.len());
            for s in strings {
                match s.parse::<SocketAddr>() {
                    Ok(a) => parsed.push(a),
                    Err(e) => {
                        unsafe { write_out_string(out_err, &format!("invalid addr {s:?}: {e}")) };
                        return CTERM_NET_ERR_INVALID;
                    }
                }
            }
            parsed
        }
    };

    let state = match StateDir::open(&dir) {
        Ok(s) => Arc::new(s),
        Err(e) => {
            unsafe { write_out_string(out_err, &format!("{e:#}")) };
            return CTERM_NET_ERR_IO;
        }
    };
    match swarm::load_state_swarm(&state) {
        Ok(Some(_)) => {}
        Ok(None) => {
            unsafe { write_out_string(out_err, "swarm mode is not enabled on this device") };
            return CTERM_NET_ERR_DENIED;
        }
        Err(e) => {
            unsafe { write_out_string(out_err, &format!("{e:#}")) };
            return CTERM_NET_ERR_DENIED;
        }
    }

    let rt = match runtime() {
        Ok(r) => r,
        Err(msg) => {
            unsafe { write_out_string(out_err, &msg) };
            return CTERM_NET_ERR_IO;
        }
    };

    let mut fds = [-1i32; 2];
    if unsafe { libc::socketpair(libc::AF_UNIX, libc::SOCK_STREAM, 0, fds.as_mut_ptr()) } != 0 {
        unsafe {
            write_out_string(
                out_err,
                &format!("socketpair: {}", std::io::Error::last_os_error()),
            );
        }
        return CTERM_NET_ERR_IO;
    }
    if let Err(msg) = configure_socket_fd(fds[0]).and_then(|()| configure_socket_fd(fds[1])) {
        unsafe {
            libc::close(fds[0]);
            libc::close(fds[1]);
            write_out_string(out_err, &msg);
        }
        return CTERM_NET_ERR_IO;
    }

    // Wrap Rust's end in RAII immediately so no error/abort path can leak fds[1].
    let rust_sock = unsafe { StdUnixStream::from_raw_fd(fds[1]) };
    let timeout = Duration::from_millis(timeout_ms.max(100));
    let dial_error: Arc<Mutex<Option<(i32, String)>>> = Arc::new(Mutex::new(None));
    let dial_error_task = dial_error.clone();
    let handle_id = next_op_id();

    let mut table = ops().lock().expect("ops mutex");
    let handle = rt.spawn(async move {
        let rust_sock = rust_sock;
        let stream = match dial::connect(state, host, &addrs, timeout).await {
            Ok(s) => s,
            Err(DialError::Denied(msg)) => {
                *dial_error_task.lock().expect("dial_error mutex") =
                    Some((CTERM_NET_ERR_DENIED, msg));
                drop(rust_sock);
                return;
            }
            Err(DialError::Unreachable(msg)) => {
                *dial_error_task.lock().expect("dial_error mutex") =
                    Some((CTERM_NET_ERR_UNREACHABLE, msg));
                drop(rust_sock);
                return;
            }
        };

        let tokio_sock = match tokio::net::UnixStream::from_std(rust_sock) {
            Ok(s) => s,
            Err(e) => {
                *dial_error_task.lock().expect("dial_error mutex") =
                    Some((CTERM_NET_ERR_IO, format!("UnixStream::from_std: {e}")));
                stream.conn.close(0u32.into(), b"");
                drop(stream._lease);
                stream.endpoint.close().await;
                return;
            }
        };

        let dial::MuxStream { endpoint, conn, send, recv, _lease, lease_revoked, .. } = stream;
        let conn_closed = conn.clone();
        pump_stream_with_lease(
            tokio_sock,
            send,
            recv,
            lease_revoked,
            async move {
                let _ = conn_closed.closed().await;
                dial::closed_error(&conn_closed)
            },
            dial_error_task,
        )
        .await;
        conn.close(0u32.into(), b"");
        drop(_lease);
        endpoint.close().await;
    });

    table.insert(
        handle_id,
        OpSlot {
            abort: handle.abort_handle(),
            receiver: None,
            dial_error,
            is_dial: true,
        },
    );

    unsafe {
        *out_fd = fds[0];
        *out_handle_id = handle_id;
    }
    CTERM_NET_OK
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cterm_net_dial_take_error(
    handle_id: u64,
    out_code: *mut i32,
    out_err: *mut *mut c_char,
) -> i32 {
    unsafe { clear_out_string(out_err) };
    let dial_error = {
        let table = ops().lock().expect("ops mutex");
        table.get(&handle_id).map(|slot| slot.dial_error.clone())
    };
    let Some(dial_error) = dial_error else {
        return 0;
    };
    let taken = dial_error.lock().expect("dial_error mutex").take();
    match taken {
        Some((code, msg)) => {
            if !out_code.is_null() {
                unsafe { *out_code = code };
            }
            unsafe { write_out_string(out_err, &msg) };
            1
        }
        None => 0,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn cterm_net_cancel_op(op_id: u64) {
    let mut table = ops().lock().expect("ops mutex");
    if let Some(slot) = table.get(&op_id) {
        slot.abort.abort();
        // Only dial handles are cleaned up here (they are never passed to cterm_net_wait_op).
        // Async ops keep their receiver slot so cterm_net_wait_op waits for the spawned task
        // to finish its current synchronous poll (e.g. installing swarm.log) before returning.
        if slot.is_dial {
            table.remove(&op_id);
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cterm_net_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

async fn wait_lease_revoked(
    rx: &mut Option<tokio::sync::watch::Receiver<Option<String>>>,
) -> String {
    let Some(rx) = rx.as_mut() else {
        return std::future::pending().await;
    };
    loop {
        if let Some(reason) = rx.borrow().clone() {
            return reason;
        }
        if rx.changed().await.is_err() {
            return std::future::pending().await;
        }
    }
}

async fn pump_stream_with_lease<W, R, F>(
    tokio_sock: tokio::net::UnixStream,
    mut remote_send: W,
    mut remote_recv: R,
    mut lease_revoked: Option<tokio::sync::watch::Receiver<Option<String>>>,
    remote_closed: F,
    dial_error: Arc<Mutex<Option<(i32, String)>>>,
) where
    W: tokio::io::AsyncWrite + Unpin + Send + 'static,
    R: tokio::io::AsyncRead + Unpin + Send + 'static,
    F: Future<Output = Option<DialError>> + Send,
{
    let (mut sock_read, mut sock_write) = tokio_sock.into_split();
    let up = tokio::spawn(async move {
        let _ = tokio::io::copy(&mut sock_read, &mut remote_send).await;
        let _ = tokio::io::AsyncWriteExt::shutdown(&mut remote_send).await;
    });
    let _up_guard = AbortOnDrop(up.abort_handle());

    tokio::pin!(remote_closed);

    let outcome: Option<(i32, String)> = tokio::select! {
        biased;
        reason = wait_lease_revoked(&mut lease_revoked) => {
            Some((CTERM_NET_ERR_DENIED, reason))
        }
        closed = &mut remote_closed => {
            if let Some(reason) = lease_revoked.as_ref().and_then(|rx| rx.borrow().clone()) {
                Some((CTERM_NET_ERR_DENIED, reason))
            } else {
                match closed {
                    Some(DialError::Denied(msg)) => Some((CTERM_NET_ERR_DENIED, msg)),
                    Some(DialError::Unreachable(msg)) => Some((CTERM_NET_ERR_UNREACHABLE, msg)),
                    None => None,
                }
            }
        }
        down = tokio::io::copy(&mut remote_recv, &mut sock_write) => {
            if let Some(reason) = lease_revoked.as_ref().and_then(|rx| rx.borrow().clone()) {
                Some((CTERM_NET_ERR_DENIED, reason))
            } else {
                match down {
                    Ok(_) => None,
                    Err(e) => Some((CTERM_NET_ERR_UNREACHABLE, format!("connection lost: {e}"))),
                }
            }
        }
    };

    if let Some(err) = outcome {
        *dial_error.lock().expect("dial_error mutex") = Some(err);
    }

    // Abort upstream and drop socket write half (closing fds[1]) only AFTER recording dial_error.
    drop(_up_guard);
    drop(sock_write);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;
    use std::os::unix::net::UnixStream as StdUnix;
    use tempfile::tempdir;

    #[test]
    fn ffi_cancel_pending_op_aborts_cleanly() {
        let op_id = register_async_op(async {
            tokio::time::sleep(Duration::from_secs(60)).await;
            OpOutcome::Json("{}".to_string())
        })
        .expect("register op");

        let canceller = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(30));
            cterm_net_cancel_op(op_id);
        });

        let mut out_json: *mut c_char = std::ptr::null_mut();
        let mut out_err: *mut c_char = std::ptr::null_mut();
        let code = unsafe { cterm_net_wait_op(op_id, &mut out_json, &mut out_err) };
        canceller.join().expect("canceller thread");

        assert_eq!(code, CTERM_NET_ERR_CANCELLED);
        assert!(out_json.is_null());
        unsafe { cterm_net_string_free(out_err) };
        assert!(!ops().lock().expect("ops mutex").contains_key(&op_id));
    }

    #[test]
    fn ffi_dial_requires_swarm_and_propagates_error() {
        let dir = tempdir().expect("tempdir");
        let state_path = dir.path().join("remote");
        let dir_c = CString::new(state_path.to_str().unwrap()).unwrap();
        let peer_id = iroh::SecretKey::generate().public();
        let peer_c = CString::new(peer_id.to_string()).unwrap();

        // 1. Unjoined state must be denied immediately.
        let mut fd: i32 = -1;
        let mut handle_id: u64 = 0;
        let mut err_ptr: *mut c_char = std::ptr::null_mut();
        let rc = unsafe {
            cterm_net_start_dial(
                dir_c.as_ptr(),
                peer_c.as_ptr(),
                std::ptr::null(),
                500,
                &mut fd,
                &mut handle_id,
                &mut err_ptr,
            )
        };
        assert_eq!(rc, CTERM_NET_ERR_DENIED);
        assert_eq!(fd, -1);
        assert!(!err_ptr.is_null());
        unsafe { cterm_net_string_free(err_ptr) };

        // 2. Joined state whose relay/peer fails dial must populate dial_error BEFORE EOF on fds[0].
        let state = StateDir::open(&state_path).expect("open state");
        let key = state.node_key().expect("node key");
        let relay_url: iroh::RelayUrl = "https://127.0.0.1:1".parse().unwrap();
        let relay_info = crate::swarm::RelayInfo::from_der(relay_url, b"fake-ca-der");
        let verified = crate::swarm::create_genesis(
            &key,
            "ios-test",
            false,
            relay_info,
            vec![crate::swarm::MemberRecord {
                id: peer_id,
                label: "host".to_string(),
                role: crate::swarm::Role::Admin,
                serves: true,
                color: None,
            }],
        )
        .expect("genesis");
        let log_bytes = crate::swarm::serialize_log(&verified.entries).expect("serialize");
        crate::swarm::install_verified_log(&state, &log_bytes).expect("install");

        let mut fd2: i32 = -1;
        let mut handle2: u64 = 0;
        let mut err2: *mut c_char = std::ptr::null_mut();
        let rc2 = unsafe {
            cterm_net_start_dial(
                dir_c.as_ptr(),
                peer_c.as_ptr(),
                std::ptr::null(),
                300,
                &mut fd2,
                &mut handle2,
                &mut err2,
            )
        };
        assert_eq!(rc2, CTERM_NET_OK);
        assert!(fd2 >= 0);
        assert!(handle2 > 0);
        unsafe { cterm_net_string_free(err2) };

        // Wait for EOF on fd2.
        let mut sock = unsafe { StdUnix::from_raw_fd(fd2) };
        sock.set_nonblocking(false).expect("blocking");
        sock.set_read_timeout(Some(Duration::from_secs(5))).expect("timeout");
        let mut buf = [0u8; 16];
        let n = sock.read(&mut buf).expect("read eof");
        assert_eq!(n, 0, "expected EOF on failed dial");

        let mut err_code: i32 = 0;
        let mut err_msg: *mut c_char = std::ptr::null_mut();
        let has_err = unsafe { cterm_net_dial_take_error(handle2, &mut err_code, &mut err_msg) };
        assert_eq!(has_err, 1);
        assert!(
            err_code == CTERM_NET_ERR_UNREACHABLE || err_code == CTERM_NET_ERR_DENIED,
            "unexpected dial error code: {err_code}"
        );
        assert!(!err_msg.is_null());
        unsafe { cterm_net_string_free(err_msg) };

        cterm_net_cancel_op(handle2);
        assert!(!ops().lock().expect("ops mutex").contains_key(&handle2));
    }

    #[test]
    fn ffi_pump_surfaces_lease_revocation_as_denied() {
        let rt = runtime().expect("runtime");
        let mut fds = [-1i32; 2];
        assert_eq!(unsafe { libc::socketpair(libc::AF_UNIX, libc::SOCK_STREAM, 0, fds.as_mut_ptr()) }, 0);
        configure_socket_fd(fds[0]).expect("cfg fd0");
        configure_socket_fd(fds[1]).expect("cfg fd1");

        let rust_sock = unsafe { StdUnixStream::from_raw_fd(fds[1]) };
        let dial_error: Arc<Mutex<Option<(i32, String)>>> = Arc::new(Mutex::new(None));
        let dial_error_task = dial_error.clone();
        let (lease_tx, lease_rx) = tokio::sync::watch::channel::<Option<String>>(None);

        let handle_id = next_op_id();
        let handle = rt.spawn(async move {
            let tokio_sock = tokio::net::UnixStream::from_std(rust_sock).expect("from_std");
            let (_peer_a, peer_b) = tokio::io::duplex(1024);
            let (remote_recv, remote_send) = tokio::io::split(peer_b);
            pump_stream_with_lease(
                tokio_sock,
                remote_send,
                remote_recv,
                Some(lease_rx),
                std::future::pending(),
                dial_error_task,
            )
            .await;
        });

        ops().lock().expect("ops mutex").insert(
            handle_id,
            OpSlot {
                abort: handle.abort_handle(),
                receiver: None,
                dial_error,
                is_dial: true,
            },
        );

        let mut client_sock = unsafe { StdUnix::from_raw_fd(fds[0]) };
        client_sock.set_nonblocking(false).expect("blocking");
        client_sock.set_read_timeout(Some(Duration::from_secs(3))).expect("timeout");

        // Trigger lease revocation on the established stream while downstream is idle.
        lease_tx.send(Some("swarm freshness lease expired".to_string())).expect("send revoke");
        let mut buf = [0u8; 16];
        let n = client_sock.read(&mut buf).expect("read eof");
        assert_eq!(n, 0, "expected EOF on lease revocation");

        let mut err_code: i32 = 0;
        let mut err_msg: *mut c_char = std::ptr::null_mut();
        let has_err = unsafe { cterm_net_dial_take_error(handle_id, &mut err_code, &mut err_msg) };
        assert_eq!(has_err, 1);
        assert_eq!(err_code, CTERM_NET_ERR_DENIED);
        assert!(!err_msg.is_null());
        let msg = unsafe { CStr::from_ptr(err_msg) }.to_str().unwrap().to_string();
        assert!(msg.contains("lease expired"), "unexpected message: {msg}");
        unsafe { cterm_net_string_free(err_msg) };
        cterm_net_cancel_op(handle_id);
    }

    #[test]
    fn ffi_cancel_during_synchronous_commit_waits_for_task_settlement() {
        let dir = tempdir().expect("tempdir");
        let committed_marker = dir.path().join("committed");
        let marker_for_task = committed_marker.clone();
        let (started_tx, started_rx) = std::sync::mpsc::channel();

        let op_id = register_async_op(async move {
            let _ = started_tx.send(());
            // Simulate synchronous disk commit (e.g. pair::install_verified_log) followed by an await.
            std::thread::sleep(Duration::from_millis(60));
            std::fs::write(&marker_for_task, b"ok").expect("write marker");
            tokio::time::sleep(Duration::from_secs(10)).await;
            OpOutcome::Json("{}".to_string())
        })
        .expect("register op");

        // Wait until the task has entered its synchronous commit section, then cancel BEFORE wait_op.
        started_rx.recv_timeout(Duration::from_secs(2)).expect("task started");
        cterm_net_cancel_op(op_id);

        let mut out_json: *mut c_char = std::ptr::null_mut();
        let mut out_err: *mut c_char = std::ptr::null_mut();
        let code = unsafe { cterm_net_wait_op(op_id, &mut out_json, &mut out_err) };
        assert_eq!(code, CTERM_NET_ERR_CANCELLED);
        // wait_op must not return until the synchronous commit section has finished.
        assert!(committed_marker.exists(), "wait_op returned before synchronous commit settled");
        if !out_err.is_null() {
            unsafe { cterm_net_string_free(out_err) };
        }
        assert!(!ops().lock().expect("ops mutex").contains_key(&op_id));
    }
}
