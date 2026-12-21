//! The per-machine `remote/` directory: this machine's key, its relay, the devices it lets in,
//! and the direct addresses hosts last answered at. Every file is private to the user: the
//! directory is `0700`, files are `0600`, and anything looser or owned by someone else is refused.

use std::{
    collections::HashMap,
    fs::{self, OpenOptions},
    io::Write,
    net::{IpAddr, SocketAddr},
    os::unix::{
        fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
        io::AsRawFd,
    },
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, anyhow, bail};
use data_encoding::HEXLOWER;
use iroh::{EndpointId, RelayUrl, SecretKey};

/// The `remote/` directory of one machine.
#[derive(Debug)]
pub struct StateDir {
    root: PathBuf,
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
        Ok(Self { root })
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

    /// Unix socket path where `cterm-net serve` accepts local `cterm-net dial` requests so
    /// outbound dials share `serve`'s single iroh endpoint instead of colliding on the relay.
    pub fn dial_proxy_socket_path(&self) -> PathBuf {
        let candidate = self.path("serve.sock");
        // macOS sun_path limit is 104 bytes (108 on Linux); leave headroom for NUL.
        if candidate.as_os_str().as_encoded_bytes().len() <= 96 {
            return candidate;
        }
        let canonical = fs::canonicalize(&self.root).unwrap_or_else(|_| self.root.clone());
        let hash = blake3::hash(canonical.as_os_str().as_encoded_bytes());
        let short = &HEXLOWER.encode(hash.as_bytes())[..16];
        std::env::temp_dir().join(format!("cterm-net-dial-{short}.sock"))
    }

    /// This machine's key, created on first use.
    pub fn node_key(&self) -> Result<SecretKey> {
        if let Some(key) = self.existing_node_key()? {
            return Ok(key);
        }
        self.with_lock("swarm.lock", || {
            if let Some(key) = self.existing_node_key()? {
                return Ok(key);
            }
            let key = SecretKey::generate();
            write_private(&self.path("node.key"), &key.to_bytes())?;
            Ok(key)
        })
    }

    pub(crate) fn existing_node_key(&self) -> Result<Option<SecretKey>> {
        let Some(bytes) = read_private(&self.path("node.key"))? else { return Ok(None) };
        let bytes: [u8; 32] = bytes.as_slice().try_into().context("node.key must hold 32 bytes")?;
        Ok(Some(SecretKey::from_bytes(&bytes)))
    }

    pub(crate) fn remove_files<'a>(&self, names: impl IntoIterator<Item = &'a str>) -> Result<()> {
        for name in names {
            let path = self.path(name);
            match fs::remove_file(&path) {
                Ok(()) => {}
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
                Err(err) => return Err(err).with_context(|| format!("removing {}", path.display())),
            }
        }
        fs::File::open(&self.root)
            .and_then(|dir| dir.sync_all())
            .with_context(|| format!("syncing {}", self.root.display()))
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


    /// The remembered direct addresses each host answered at (most recent first, keeping both
    /// local/LAN and public addresses when available).
    pub fn addresses(&self) -> Result<HashMap<EndpointId, Vec<SocketAddr>>> {
        let Some(text) = read_private(&self.path("addresses"))? else { return Ok(HashMap::new()) };
        let mut map: HashMap<EndpointId, Vec<SocketAddr>> = HashMap::new();
        for line in String::from_utf8_lossy(&text).lines() {
            let mut parts = line.split_whitespace();
            let Some(id) = parts.next().and_then(|s| s.parse::<EndpointId>().ok()) else {
                continue;
            };
            let entry = map.entry(id).or_default();
            for token in parts {
                if let Ok(addr) = token.parse::<SocketAddr>()
                    && !entry.contains(&addr)
                {
                    entry.push(addr);
                }
            }
        }
        map.retain(|_, addrs| !addrs.is_empty());
        Ok(map)
    }

    pub fn remember_address(&self, id: &EndpointId, addr: SocketAddr) -> Result<()> {
        self.with_lock("addresses.lock", || {
            let mut all = self.addresses()?;
            let existing = all.entry(*id).or_default();
            if existing.first() == Some(&addr) {
                return Ok(());
            }
            let mut next = Vec::with_capacity(4);
            next.push(addr);
            let target_local = is_local_ip(addr.ip());
            let mut same_class = 1usize;
            let mut other_class = 0usize;
            for &prev in existing.iter() {
                if prev == addr {
                    continue;
                }
                if is_local_ip(prev.ip()) == target_local {
                    if same_class < 2 {
                        next.push(prev);
                        same_class += 1;
                    }
                } else if other_class < 2 {
                    next.push(prev);
                    other_class += 1;
                }
            }
            *existing = next;
            let mut ids: Vec<_> = all.keys().copied().collect();
            ids.sort_by_key(|k| k.to_string());
            let mut text = String::new();
            for peer_id in ids {
                if let Some(addrs) = all.get(&peer_id)
                    && !addrs.is_empty()
                {
                    text.push_str(&peer_id.to_string());
                    for a in addrs {
                        text.push(' ');
                        text.push_str(&a.to_string());
                    }
                    text.push('\n');
                }
            }
            write_private(&self.path("addresses"), text.as_bytes())
        })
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


fn is_local_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            v4.is_private()
                || v4.is_link_local()
                || v4.is_loopback()
                // CGNAT 100.64.0.0/10 (Tailscale, etc.)
                || (v4.octets()[0] == 100 && (v4.octets()[1] & 0b1100_0000) == 64)
        }
        IpAddr::V6(v6) => {
            v6.is_loopback()
                || v6.is_unique_local()
                || (v6.segments()[0] & 0xffc0) == 0xfe80
        }
    }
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

    #[test]
    fn remember_address_preserves_both_local_and_public_ips() {
        let (_dir, state) = state();
        let peer = SecretKey::generate().public();
        let lan: SocketAddr = "192.168.68.84:57527".parse().unwrap();
        let wan: SocketAddr = "24.4.192.178:57527".parse().unwrap();
        let wan2: SocketAddr = "24.4.192.178:57528".parse().unwrap();
        let wan3: SocketAddr = "24.4.192.178:57529".parse().unwrap();

        state.remember_address(&peer, lan).unwrap();
        state.remember_address(&peer, wan).unwrap();
        state.remember_address(&peer, wan2).unwrap();
        state.remember_address(&peer, wan3).unwrap();

        let addrs = state.addresses().unwrap().remove(&peer).unwrap();
        assert_eq!(addrs[0], wan3);
        assert!(addrs.contains(&lan), "WAN updates must not evict remembered LAN address: {addrs:?}");
        assert!(addrs.len() <= 4);
    }

    #[test]
    fn dial_proxy_socket_path_respects_unix_path_limit() {
        let dir = tempfile::tempdir().unwrap();
        let deep = dir
            .path()
            .join("a_very_long_directory_name_segment_one")
            .join("a_very_long_directory_name_segment_two")
            .join("a_very_long_directory_name_segment_three");
        let state = StateDir::open(&deep).unwrap();
        let sock = state.dial_proxy_socket_path();
        assert!(sock.as_os_str().as_encoded_bytes().len() <= 100, "sock path too long: {}", sock.display());
    }
}
