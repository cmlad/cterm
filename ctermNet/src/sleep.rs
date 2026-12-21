//! Idle sleep inhibition for `cterm-net serve`.
//!
//! While any authorized remote session is active, holds a macOS `PreventUserIdleSystemSleep`
//! assertion. When the last session detaches, keeps the assertion for a cooldown window (default
//! 30 minutes) so follow-up connections can reach the Mac without it sleeping in between.

use std::{
    sync::{Arc, Mutex},
    time::Duration,
};

/// How long to keep the machine awake after the last authorized session disconnects.
pub const DEFAULT_KEEP_AWAKE: Duration = Duration::from_secs(30 * 60);

const ASSERTION_REASON: &str = "cterm-net remote session";

pub trait PowerAssertionBackend: Send + Sync + 'static {
    type Token: Send;

    fn acquire(&self, reason: &str) -> Option<Self::Token>;
    fn release(&self, token: Self::Token);
}

#[derive(Default)]
pub struct SystemPowerBackend;

#[cfg(target_os = "macos")]
mod platform {
    use std::ffi::c_void;
    use std::ptr;

    use super::PowerAssertionBackend;

    type CFAllocatorRef = *const c_void;
    type CFStringRef = *const c_void;
    type CFStringEncoding = u32;
    type IOPMAssertionLevel = u32;
    type IOPMAssertionID = u32;
    type IOReturn = i32;

    const K_CF_STRING_ENCODING_UTF8: CFStringEncoding = 0x0800_0100;
    const K_IOPM_ASSERTION_LEVEL_ON: IOPMAssertionLevel = 255;
    const K_IORETURN_SUCCESS: IOReturn = 0;
    const ASSERTION_TYPE: &str = "PreventUserIdleSystemSleep";

    #[link(name = "IOKit", kind = "framework")]
    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFStringCreateWithBytes(
            alloc: CFAllocatorRef,
            bytes: *const u8,
            num_bytes: isize,
            encoding: CFStringEncoding,
            is_external_representation: u8,
        ) -> CFStringRef;
        fn CFRelease(cf: *const c_void);
        fn IOPMAssertionCreateWithName(
            assertion_type: CFStringRef,
            assertion_level: IOPMAssertionLevel,
            assertion_name: CFStringRef,
            assertion_id: *mut IOPMAssertionID,
        ) -> IOReturn;
        fn IOPMAssertionRelease(assertion_id: IOPMAssertionID) -> IOReturn;
    }

    struct CfString(CFStringRef);

    impl CfString {
        fn new(s: &str) -> Option<Self> {
            let len = isize::try_from(s.len()).ok()?;
            let ptr = unsafe {
                CFStringCreateWithBytes(
                    ptr::null(),
                    s.as_ptr(),
                    len,
                    K_CF_STRING_ENCODING_UTF8,
                    0,
                )
            };
            if ptr.is_null() { None } else { Some(Self(ptr)) }
        }
    }

    impl Drop for CfString {
        fn drop(&mut self) {
            unsafe { CFRelease(self.0) };
        }
    }

    impl PowerAssertionBackend for super::SystemPowerBackend {
        type Token = IOPMAssertionID;

        fn acquire(&self, reason: &str) -> Option<Self::Token> {
            let assertion_type = CfString::new(ASSERTION_TYPE)?;
            let assertion_name = CfString::new(reason)?;
            let mut id: IOPMAssertionID = 0;
            let rc = unsafe {
                IOPMAssertionCreateWithName(
                    assertion_type.0,
                    K_IOPM_ASSERTION_LEVEL_ON,
                    assertion_name.0,
                    &mut id,
                )
            };
            if rc == K_IORETURN_SUCCESS {
                Some(id)
            } else {
                eprintln!("cterm-net: IOPMAssertionCreateWithName failed (IOReturn {rc})");
                None
            }
        }

        fn release(&self, token: Self::Token) {
            let rc = unsafe { IOPMAssertionRelease(token) };
            if rc != K_IORETURN_SUCCESS {
                eprintln!("cterm-net: IOPMAssertionRelease({token}) failed (IOReturn {rc})");
            }
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod platform {
    use super::PowerAssertionBackend;

    impl PowerAssertionBackend for super::SystemPowerBackend {
        type Token = ();

        fn acquire(&self, _reason: &str) -> Option<Self::Token> {
            Some(())
        }

        fn release(&self, _token: Self::Token) {}
    }
}

struct SleepState<T> {
    active: usize,
    generation: u64,
    token: Option<T>,
    cooldown_task: Option<tokio::task::JoinHandle<()>>,
}

struct SleepInner<B: PowerAssertionBackend> {
    backend: B,
    cooldown: Duration,
    reason: &'static str,
    state: Mutex<SleepState<B::Token>>,
}

impl<B: PowerAssertionBackend> Drop for SleepInner<B> {
    fn drop(&mut self) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(task) = st.cooldown_task.take() {
            task.abort();
        }
        if let Some(token) = st.token.take() {
            self.backend.release(token);
        }
    }
}

pub struct SleepInhibitor<B: PowerAssertionBackend = SystemPowerBackend> {
    inner: Arc<SleepInner<B>>,
}

impl<B: PowerAssertionBackend> Clone for SleepInhibitor<B> {
    fn clone(&self) -> Self {
        Self { inner: Arc::clone(&self.inner) }
    }
}

impl SleepInhibitor<SystemPowerBackend> {
    pub fn new(cooldown: Duration) -> Self {
        Self::with_backend(SystemPowerBackend, cooldown)
    }
}

impl<B: PowerAssertionBackend> SleepInhibitor<B> {
    pub fn with_backend(backend: B, cooldown: Duration) -> Self {
        Self {
            inner: Arc::new(SleepInner {
                backend,
                cooldown,
                reason: ASSERTION_REASON,
                state: Mutex::new(SleepState {
                    active: 0,
                    generation: 0,
                    token: None,
                    cooldown_task: None,
                }),
            }),
        }
    }

    /// Marks an authorized session as active and returns a guard that begins the post-disconnect
    /// cooldown once the last active session ends.
    pub fn session_started(&self) -> SleepGuard<B> {
        let mut st = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        st.active += 1;
        st.generation = st.generation.wrapping_add(1);
        if let Some(task) = st.cooldown_task.take() {
            task.abort();
        }
        if st.token.is_none() {
            st.token = self.inner.backend.acquire(self.inner.reason);
        }
        SleepGuard { inner: Arc::clone(&self.inner) }
    }
}

pub struct SleepGuard<B: PowerAssertionBackend = SystemPowerBackend> {
    inner: Arc<SleepInner<B>>,
}

impl<B: PowerAssertionBackend> Drop for SleepGuard<B> {
    fn drop(&mut self) {
        let mut st = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        st.active = st.active.saturating_sub(1);
        if st.active > 0 {
            return;
        }
        if self.inner.cooldown.is_zero() {
            if let Some(token) = st.token.take() {
                self.inner.backend.release(token);
            }
            return;
        }
        if st.token.is_none() {
            return;
        }
        st.generation = st.generation.wrapping_add(1);
        let generation = st.generation;
        if let Some(task) = st.cooldown_task.take() {
            task.abort();
        }
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            if let Some(token) = st.token.take() {
                self.inner.backend.release(token);
            }
            return;
        };
        let weak = Arc::downgrade(&self.inner);
        let cooldown = self.inner.cooldown;
        st.cooldown_task = Some(handle.spawn(async move {
            tokio::time::sleep(cooldown).await;
            let Some(inner) = weak.upgrade() else { return };
            let mut st = inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if st.active == 0 && st.generation == generation {
                st.cooldown_task = None;
                if let Some(token) = st.token.take() {
                    inner.backend.release(token);
                }
            }
        }));
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use super::*;

    #[derive(Clone, Default)]
    struct MockBackend {
        acquires: Arc<AtomicUsize>,
        releases: Arc<AtomicUsize>,
        held: Arc<AtomicUsize>,
    }

    impl PowerAssertionBackend for MockBackend {
        type Token = usize;

        fn acquire(&self, _reason: &str) -> Option<Self::Token> {
            let n = self.acquires.fetch_add(1, Ordering::SeqCst) + 1;
            self.held.fetch_add(1, Ordering::SeqCst);
            Some(n)
        }

        fn release(&self, _token: Self::Token) {
            self.releases.fetch_add(1, Ordering::SeqCst);
            self.held.fetch_sub(1, Ordering::SeqCst);
        }
    }

    #[tokio::test]
    async fn holds_through_cooldown_then_releases() {
        let backend = MockBackend::default();
        let inhibitor = SleepInhibitor::with_backend(backend.clone(), Duration::from_millis(60));

        assert_eq!(backend.held.load(Ordering::SeqCst), 0);

        let guard = inhibitor.session_started();
        assert_eq!(backend.acquires.load(Ordering::SeqCst), 1);
        assert_eq!(backend.held.load(Ordering::SeqCst), 1);

        drop(guard);
        // Still held immediately after disconnect.
        assert_eq!(backend.held.load(Ordering::SeqCst), 1);
        tokio::time::sleep(Duration::from_millis(25)).await;
        assert_eq!(backend.held.load(Ordering::SeqCst), 1);

        // Released after cooldown expires.
        tokio::time::sleep(Duration::from_millis(70)).await;
        assert_eq!(backend.held.load(Ordering::SeqCst), 0);
        assert_eq!(backend.releases.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn reconnect_during_cooldown_resets_window_without_reacquiring() {
        let backend = MockBackend::default();
        let inhibitor = SleepInhibitor::with_backend(backend.clone(), Duration::from_millis(80));

        let g1 = inhibitor.session_started();
        drop(g1);
        tokio::time::sleep(Duration::from_millis(45)).await;
        assert_eq!(backend.held.load(Ordering::SeqCst), 1);

        // Reconnect before the first cooldown expires.
        let g2 = inhibitor.session_started();
        assert_eq!(backend.acquires.load(Ordering::SeqCst), 1);
        tokio::time::sleep(Duration::from_millis(55)).await;
        // Original 80ms deadline passed, but g2 is still active.
        assert_eq!(backend.held.load(Ordering::SeqCst), 1);

        drop(g2);
        // Fresh 80ms cooldown starts now.
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert_eq!(backend.held.load(Ordering::SeqCst), 1);

        tokio::time::sleep(Duration::from_millis(80)).await;
        assert_eq!(backend.held.load(Ordering::SeqCst), 0);
        assert_eq!(backend.releases.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn overlapping_sessions_wait_for_last_disconnect() {
        let backend = MockBackend::default();
        let inhibitor = SleepInhibitor::with_backend(backend.clone(), Duration::from_millis(50));

        let g1 = inhibitor.session_started();
        let g2 = inhibitor.session_started();
        assert_eq!(backend.acquires.load(Ordering::SeqCst), 1);

        drop(g1);
        tokio::time::sleep(Duration::from_millis(80)).await;
        // g2 is still active so assertion stays held.
        assert_eq!(backend.held.load(Ordering::SeqCst), 1);

        drop(g2);
        tokio::time::sleep(Duration::from_millis(80)).await;
        assert_eq!(backend.held.load(Ordering::SeqCst), 0);
        assert_eq!(backend.releases.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn dropping_inhibitor_releases_pending_cooldown_immediately() {
        let backend = MockBackend::default();
        let inhibitor = SleepInhibitor::with_backend(backend.clone(), Duration::from_secs(1800));

        let guard = inhibitor.session_started();
        drop(guard);
        assert_eq!(backend.held.load(Ordering::SeqCst), 1);

        drop(inhibitor);
        assert_eq!(backend.held.load(Ordering::SeqCst), 0);
        assert_eq!(backend.releases.load(Ordering::SeqCst), 1);
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn macos_system_backend_acquires_and_releases_iokit_assertion() {
        let backend = SystemPowerBackend;
        let token = backend.acquire("cterm-net unit test");
        assert!(token.is_some(), "expected IOPMAssertionCreateWithName to succeed");
        backend.release(token.unwrap());
    }
}
