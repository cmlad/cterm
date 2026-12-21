//! The per-machine `remote/` directory: this machine's key, its relay, the devices it lets in,
//! and the direct addresses hosts last answered at. Every file is private to the user: the
//! directory is `0700`, files are `0600`, and anything looser or owned by someone else is refused.

use std::{
    collections::{HashMap, HashSet},
    fs::{self, OpenOptions},
    io::Write,
    net::SocketAddr,
    os::unix::{
        fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
        io::AsRawFd,
    },
    path::{Path, PathBuf},
    sync::Mutex,
    time::SystemTime,
};

use anyhow::{Context, Result, anyhow, bail};
use data_encoding::HEXLOWER;
use iroh::{EndpointId, RelayUrl, SecretKey};

/// The `remote/` directory of one machine.
#[derive(Debug)]
pub struct StateDir {
    root: PathBuf,
    authorized: Mutex<Option<(SystemTime, HashSet<EndpointId>)>>,
}

impl StateDir {
    /// Opens (creating it `0700` if missing) the state directory at `root`.
    pub fn open(root: impl Into<PathBuf>) -> Result<Self> {
        let root = root.into();
        if !root.exists() {
            fs::create_dir_all(&root).with_context(|| format!("creating {}", root.display()))?;
            fs::set_permissions(&root, fs::Permissions::from_mode(0o700))?;
        }
        check_private(&root, true)?;
        Ok(Self { root, authorized: Mutex::new(None) })
    }

    /// The default directory: `~/Library/Application Support/cterm/remote` on macOS,
    /// `${XDG_CONFIG_HOME:-~/.config}/cterm/remote` elsewhere.
    pub fn default_path() -> Result<PathBuf> {
        let home = std::env::var_os("HOME").context("HOME is not set")?;
        let home = PathBuf::from(home);
        if cfg!(target_os = "macos") {
            return Ok(home.join("Library/Application Support/cterm/remote"));
        }
        let config = std::env::var_os("XDG_CONFIG_HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".config"));
        Ok(config.join("cterm/remote"))
    }

    pub fn path(&self, name: &str) -> PathBuf {
        self.root.join(name)
    }

    /// This machine's key, created on first use.
    pub fn node_key(&self) -> Result<SecretKey> {
        let path = self.path("node.key");
        match read_private(&path)? {
            Some(bytes) => {
                let bytes: [u8; 32] =
                    bytes.as_slice().try_into().context("node.key must hold 32 bytes")?;
                Ok(SecretKey::from_bytes(&bytes))
            }
            None => {
                let key = SecretKey::generate();
                write_private(&path, &key.to_bytes())?;
                Ok(key)
            }
        }
    }

    /// The relay this machine uses, if one is configured.
    pub fn relay(&self) -> Result<Option<RelayUrl>> {
        let Some(text) = read_private(&self.path("relay"))? else { return Ok(None) };
        let line = String::from_utf8(text).context("relay is not UTF-8")?;
        let line = line.trim();
        if line.is_empty() {
            return Ok(None);
        }
        Ok(Some(line.parse().with_context(|| format!("relay URL {line:?}"))?))
    }

    /// The relay's root certificate (DER), pinned by every connection to the relay.
    pub fn relay_ca(&self) -> Result<Option<Vec<u8>>> {
        read_private(&self.path("relay-ca.der"))
    }

    pub fn set_relay(&self, url: &RelayUrl, ca: &[u8]) -> Result<()> {
        write_private(&self.path("relay-ca.der"), ca)?;
        write_private(&self.path("relay"), format!("{url}\n").as_bytes())
    }

    /// Whether `id` is listed in `authorized_devices`. The file is re-read when it changes, so
    /// edits (pairing, revoking by hand) apply to the next connection.
    pub fn is_authorized(&self, id: &EndpointId) -> Result<bool> {
        let path = self.path("authorized_devices");
        let modified = match fs::metadata(&path) {
            Ok(meta) => meta.modified()?,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(false),
            Err(err) => return Err(err.into()),
        };
        let mut cache = self.authorized.lock().expect("authorized cache lock");
        if cache.as_ref().map(|(at, _)| *at) != Some(modified) {
            let ids = self.devices()?.into_iter().map(|(id, _)| id).collect();
            *cache = Some((modified, ids));
        }
        Ok(cache.as_ref().is_some_and(|(_, ids)| ids.contains(id)))
    }

    /// The devices in `authorized_devices`, with their labels.
    pub fn devices(&self) -> Result<Vec<(EndpointId, String)>> {
        let Some(text) = read_private(&self.path("authorized_devices"))? else {
            return Ok(Vec::new());
        };
        Ok(parse_id_lines(&String::from_utf8_lossy(&text)))
    }

    /// Adds `id` (replacing an earlier line for it) to `authorized_devices`.
    pub fn authorize(&self, id: &EndpointId, label: &str) -> Result<()> {
        let mut devices = self.devices()?;
        devices.retain(|(d, _)| d != id);
        devices.push((*id, sanitize_label(label)));
        self.write_devices(&devices)
    }

    /// Removes `id` from `authorized_devices`. Returns whether it was listed.
    pub fn revoke(&self, id: &EndpointId) -> Result<bool> {
        let mut devices = self.devices()?;
        let before = devices.len();
        devices.retain(|(d, _)| d != id);
        self.write_devices(&devices)?;
        Ok(devices.len() != before)
    }

    fn write_devices(&self, devices: &[(EndpointId, String)]) -> Result<()> {
        let mut text = String::from("# node-id label — devices allowed to connect to this machine\n");
        for (id, label) in devices {
            text.push_str(&format!("{id} {label}\n"));
        }
        write_private(&self.path("authorized_devices"), text.as_bytes())
    }

    /// The last direct address each host answered at.
    pub fn addresses(&self) -> Result<HashMap<EndpointId, SocketAddr>> {
        let Some(text) = read_private(&self.path("addresses"))? else { return Ok(HashMap::new()) };
        Ok(String::from_utf8_lossy(&text)
            .lines()
            .filter_map(|line| {
                let mut parts = line.split_whitespace();
                Some((parts.next()?.parse().ok()?, parts.next()?.parse().ok()?))
            })
            .collect())
    }

    pub fn remember_address(&self, id: &EndpointId, addr: SocketAddr) -> Result<()> {
        let mut all = self.addresses()?;
        if all.get(id) == Some(&addr) {
            return Ok(());
        }
        all.insert(*id, addr);
        let text: String = all.iter().map(|(id, addr)| format!("{id} {addr}\n")).collect();
        write_private(&self.path("addresses"), text.as_bytes())
    }

    /// Whether this machine has been switched into swarm mode.
    pub fn is_swarm_enabled(&self) -> Result<bool> {
        Ok(read_private(&self.path("swarm.enabled"))?.is_some())
    }

    /// Durably marks this machine as operating in swarm mode.
    pub fn mark_swarm_enabled(&self) -> Result<()> {
        write_private(&self.path("swarm.enabled"), b"1\n")
    }

    /// Runs `f` while holding an exclusive `flock` on a private `0600` lock file in this state dir.
    pub fn with_lock<T>(&self, name: &str, f: impl FnOnce() -> Result<T>) -> Result<T> {
        lock_file(&self.path(name), f)
    }
}

/// Runs `f` while holding an exclusive `flock` on a private `0600` lock file at `path`.
pub(crate) fn lock_file<T>(path: &Path, f: impl FnOnce() -> Result<T>) -> Result<T> {
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .mode(0o600)
        .open(path)
        .with_context(|| format!("opening lock {}", path.display()))?;
    check_private(path, false)?;
    let fd = file.as_raw_fd();
    loop {
        // SAFETY: `fd` is an open file descriptor owned by `file`.
        let rc = unsafe { libc::flock(fd, libc::LOCK_EX) };
        if rc == 0 {
            break;
        }
        let err = std::io::Error::last_os_error();
        if err.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return Err(err).with_context(|| format!("locking {}", path.display()));
    }
    struct UnlockGuard(libc::c_int);
    impl Drop for UnlockGuard {
        fn drop(&mut self) {
            // SAFETY: `self.0` is still open until `file` drops after `_guard`.
            unsafe {
                libc::flock(self.0, libc::LOCK_UN);
            }
        }
    }
    let _guard = UnlockGuard(fd);
    let result = f();
    drop(_guard);
    drop(file);
    result
}

/// Non-blocking exclusive `flock` on a private `0600` file. Returns `Ok(Some(file))` holding the
/// lock until dropped, or `Ok(None)` if another process currently holds it.
#[cfg(feature = "relay")]
pub(crate) fn try_lock_file_exclusive(path: &Path) -> Result<Option<fs::File>> {
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .mode(0o600)
        .open(path)
        .with_context(|| format!("opening lock {}", path.display()))?;
    check_private(path, false)?;
    let fd = file.as_raw_fd();
    loop {
        // SAFETY: `fd` is an open file descriptor owned by `file`.
        let rc = unsafe { libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB) };
        if rc == 0 {
            return Ok(Some(file));
        }
        let err = std::io::Error::last_os_error();
        if err.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        if err.kind() == std::io::ErrorKind::WouldBlock {
            return Ok(None);
        }
        return Err(err).with_context(|| format!("try-locking {}", path.display()));
    }
}

/// `<node-id> <label…>` lines; blank lines, `#` comments and unparsable ids are skipped.
pub(crate) fn parse_id_lines(text: &str) -> Vec<(EndpointId, String)> {
    text.lines()
        .filter_map(|line| {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') {
                return None;
            }
            let (id, label) = line.split_once(char::is_whitespace).unwrap_or((line, ""));
            Some((id.parse().ok()?, label.trim().to_string()))
        })
        .collect()
}

/// A label kept to one printable line.
pub(crate) fn sanitize_label(label: &str) -> String {
    let clean: String = label.chars().filter(|c| !c.is_control()).take(64).collect();
    let clean = clean.trim();
    if clean.is_empty() { "device".into() } else { clean.into() }
}

/// Refuses `path` unless it is the user's own and closed to everyone else.
fn check_private(path: &Path, is_dir: bool) -> Result<()> {
    let meta = fs::symlink_metadata(path)?;
    if meta.file_type().is_symlink() {
        bail!("{} is a symlink", path.display());
    }
    if meta.is_dir() != is_dir {
        bail!("{} is not a {}", path.display(), if is_dir { "directory" } else { "file" });
    }
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    if meta.uid() != uid {
        bail!("{} is not owned by this user", path.display());
    }
    if meta.mode() & 0o077 != 0 {
        bail!("{} is accessible to other users (mode {:o})", path.display(), meta.mode() & 0o777);
    }
    Ok(())
}

/// A private file's bytes, or `None` when it does not exist.
pub(crate) fn read_private(path: &Path) -> Result<Option<Vec<u8>>> {
    match check_private(path, false) {
        Ok(()) => Ok(Some(fs::read(path)?)),
        Err(err) => match err.downcast_ref::<std::io::Error>() {
            Some(io) if io.kind() == std::io::ErrorKind::NotFound => Ok(None),
            _ => Err(err),
        },
    }
}

/// Replaces `path` atomically with `bytes`, mode `0600`, fsyncing both file and parent directory.
pub fn write_private(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut rand = [0u8; 8];
    getrandom::fill(&mut rand).map_err(|err| anyhow!("random temp suffix: {err}"))?;
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(|| anyhow!("invalid file path {}", path.display()))?;
    let tmp = path.with_file_name(format!(".{name}.tmp.{}.{}", std::process::id(), HEXLOWER.encode(&rand)));
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)
        .with_context(|| format!("creating {}", tmp.display()))?;
    if let Err(err) = file.write_all(bytes).and_then(|()| file.sync_all()) {
        drop(file);
        let _ = fs::remove_file(&tmp);
        return Err(err.into());
    }
    drop(file);
    if let Err(err) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(err).with_context(|| format!("replacing {}", path.display()));
    }
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        let dir = fs::File::open(parent)
            .with_context(|| format!("opening parent dir {}", parent.display()))?;
        dir.sync_all()
            .with_context(|| format!("fsyncing parent dir {}", parent.display()))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state() -> (tempfile::TempDir, StateDir) {
        let dir = tempfile::tempdir().unwrap();
        let state = StateDir::open(dir.path().join("remote")).unwrap();
        (dir, state)
    }

    #[test]
    fn authorized_devices_reload_after_edit() {
        let (_dir, state) = state();
        let a = SecretKey::generate().public();
        let b = SecretKey::generate().public();
        assert!(!state.is_authorized(&a).unwrap());
        state.authorize(&a, "laptop").unwrap();
        assert!(state.is_authorized(&a).unwrap());
        // A hand edit that replaces a with b is seen by the next check.
        std::thread::sleep(std::time::Duration::from_millis(20));
        write_private(&state.path("authorized_devices"), format!("{b} phone\n").as_bytes()).unwrap();
        assert!(!state.is_authorized(&a).unwrap());
        assert!(state.is_authorized(&b).unwrap());
    }

    #[test]
    fn loose_permissions_are_refused() {
        let (dir, state) = state();
        state.node_key().unwrap();
        fs::set_permissions(state.path("node.key"), fs::Permissions::from_mode(0o644)).unwrap();
        assert!(state.node_key().is_err());

        let open = dir.path().join("open");
        fs::create_dir(&open).unwrap();
        fs::set_permissions(&open, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(StateDir::open(&open).is_err());
    }
}
