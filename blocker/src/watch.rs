//! A kqueue wait for the block daemon. It wakes on changes to the files the block protects,
//! on pause and resume requests, on session edits, or when a timer runs out. The timer uses the
//! continuous clock, so a block that ends while the Mac sleeps clears as soon as it wakes.

use std::collections::HashMap;
use std::ffi::CString;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Which part of the daemon an event concerns.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Kind {
    /// Hosts, pf.conf, the anchor, or their folders. These need a full check.
    System,
    /// The privileged session directory.
    Control,
    /// The user's status directory also contains unrelated history and app files.
    User,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Wake {
    pub system: bool,
    pub control: bool,
    pub user: bool,
}

struct Watch {
    path: PathBuf,
    kind: Kind,
    fd: i32,
}

pub struct Watcher {
    kq: Arc<OwnedFd>,
    watches: HashMap<PathBuf, Watch>,
}

const TIMER_ID: usize = 1;
const DNS_ID: usize = 2;
const VNODE_FLAGS: u32 = libc::NOTE_WRITE
    | libc::NOTE_EXTEND
    | libc::NOTE_DELETE
    | libc::NOTE_RENAME
    | libc::NOTE_ATTRIB
    | libc::NOTE_REVOKE
    | libc::NOTE_LINK;
/// Bursts such as an editor's save, or the daemon's own atomic writes, become one pass.
pub const COALESCE: Duration = Duration::from_millis(200);

impl Watcher {
    pub fn new() -> Result<Self, String> {
        let kq = unsafe { libc::kqueue() };
        if kq < 0 {
            return Err(format!("Could not watch the block files: {}", std::io::Error::last_os_error()));
        }
        let kq = Arc::new(unsafe { OwnedFd::from_raw_fd(kq) });
        let watcher = Self { kq, watches: HashMap::new() };
        if !watcher.apply(&[event(DNS_ID, libc::EVFILT_USER, libc::EV_ADD | libc::EV_CLEAR, 0, 0)]) {
            return Err(format!("Could not watch DNS updates: {}", std::io::Error::last_os_error()));
        }
        Ok(watcher)
    }

    /// Let a worker wake the blocked event loop without polling. Sharing ownership
    /// keeps a late signal from targeting an unrelated, reused descriptor.
    pub fn dns_notifier(&self) -> impl FnOnce() + Send + 'static {
        let kq = Arc::clone(&self.kq);
        move || {
            let trigger = event(DNS_ID, libc::EVFILT_USER, 0, libc::NOTE_TRIGGER, 0);
            unsafe { libc::kevent(kq.as_raw_fd(), &trigger, 1, std::ptr::null_mut(), 0, std::ptr::null()) };
        }
    }

    /// Watches exactly `wanted`. Paths that don't exist yet are skipped; their folder
    /// should be in the list so that their creation wakes the daemon.
    /// Returns true when every control directory is being watched.
    pub fn sync(&mut self, wanted: &[(PathBuf, Kind)]) -> bool {
        let keep: HashMap<&Path, Kind> = wanted.iter().map(|(path, kind)| (path.as_path(), *kind)).collect();
        let stale: Vec<PathBuf> = self
            .watches
            .iter()
            .filter(|(path, watch)| keep.get(path.as_path()) != Some(&watch.kind))
            .map(|(path, _)| path.clone())
            .collect();
        for path in stale {
            self.drop_watch(&path);
        }
        for (path, kind) in wanted {
            if self.watches.contains_key(path) {
                continue;
            }
            let Ok(name) = CString::new(path.as_os_str().as_bytes()) else { continue };
            let fd = unsafe { libc::open(name.as_ptr(), libc::O_EVTONLY | libc::O_CLOEXEC) };
            if fd < 0 {
                continue;
            }
            let change = event(fd as usize, libc::EVFILT_VNODE, libc::EV_ADD | libc::EV_CLEAR, VNODE_FLAGS, 0);
            if self.apply(&[change]) {
                self.watches.insert(path.clone(), Watch { path: path.clone(), kind: *kind, fd });
            } else {
                unsafe { libc::close(fd) };
            }
        }
        wanted.iter().all(|(path, kind)| *kind == Kind::System || self.watches.contains_key(path))
    }

    #[cfg(test)]
    pub fn watching(&self) -> usize {
        self.watches.len()
    }

    /// Blocks until a watched file changes or `timeout` passes. Events that arrive within
    /// `COALESCE` of the first are folded into the same wake.
    pub fn wait(&mut self, timeout: Duration) -> Wake {
        let mut wake = Wake::default();
        let seconds = timeout.as_secs().max(1) as isize;
        let timer = event(
            TIMER_ID,
            libc::EVFILT_TIMER,
            libc::EV_ADD | libc::EV_ONESHOT,
            libc::NOTE_SECONDS | libc::NOTE_MACH_CONTINUOUS_TIME,
            seconds,
        );
        let continuous = self.apply(&[timer]);
        // Without the continuous timer a plain timeout still works, capped so a sleep
        // can't delay the end of a block by much.
        let fallback = if continuous { None } else { Some(timeout.min(Duration::from_secs(60))) };
        if self.collect(&mut wake, fallback) {
            let until = Instant::now() + COALESCE;
            loop {
                let left = until.saturating_duration_since(Instant::now());
                if left.is_zero() || !self.collect(&mut wake, Some(left)) {
                    break;
                }
            }
        }
        if continuous && (wake.system || wake.control || wake.user) {
            let _ = self.apply(&[event(TIMER_ID, libc::EVFILT_TIMER, libc::EV_DELETE, 0, 0)]);
        }
        wake
    }

    /// Reads one batch of events. Returns true when a file event arrived.
    fn collect(&mut self, wake: &mut Wake, timeout: Option<Duration>) -> bool {
        let mut events: [libc::kevent; 16] = unsafe { std::mem::zeroed() };
        let spec = timeout.map(|duration| libc::timespec {
            tv_sec: duration.as_secs() as libc::time_t,
            tv_nsec: duration.subsec_nanos() as libc::c_long,
        });
        let pointer = spec.as_ref().map_or(std::ptr::null(), |spec| spec as *const libc::timespec);
        let count = unsafe { libc::kevent(self.kq.as_raw_fd(), std::ptr::null(), 0, events.as_mut_ptr(), events.len() as i32, pointer) };
        if count <= 0 {
            return false;
        }
        let mut file_event = false;
        let mut gone = Vec::new();
        for item in &events[..count as usize] {
            if item.filter == libc::EVFILT_USER && item.ident == DNS_ID {
                wake.control = true;
                continue;
            }
            if item.filter != libc::EVFILT_VNODE {
                continue;
            }
            let Some(watch) = self.watches.values().find(|watch| watch.fd as usize == item.ident) else { continue };
            file_event = true;
            let replaced = item.fflags & (libc::NOTE_DELETE | libc::NOTE_RENAME | libc::NOTE_REVOKE) != 0;
            match watch.kind {
                Kind::System => wake.system = true,
                Kind::User if !replaced => wake.user = true,
                Kind::Control | Kind::User => wake.control = true,
            }
            // A replaced file keeps the old inode open. Reopen it on the next sync.
            if replaced {
                gone.push(watch.path.clone());
            }
        }
        for path in gone {
            self.drop_watch(&path);
        }
        file_event
    }

    fn drop_watch(&mut self, path: &Path) {
        if let Some(watch) = self.watches.remove(path) {
            // Closing the descriptor removes its kevent.
            unsafe { libc::close(watch.fd) };
        }
    }

    fn apply(&self, changes: &[libc::kevent]) -> bool {
        let result = unsafe {
            libc::kevent(self.kq.as_raw_fd(), changes.as_ptr(), changes.len() as i32, std::ptr::null_mut(), 0, std::ptr::null())
        };
        result >= 0
    }
}

impl Drop for Watcher {
    fn drop(&mut self) {
        for watch in self.watches.values() {
            unsafe { libc::close(watch.fd) };
        }
    }
}

fn event(ident: usize, filter: i16, flags: u16, fflags: u32, data: isize) -> libc::kevent {
    libc::kevent { ident, filter, flags, fflags, data, udata: std::ptr::null_mut() }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("focus-watch-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn wanted(dir: &Path, file: &Path) -> Vec<(PathBuf, Kind)> {
        vec![(dir.to_path_buf(), Kind::System), (file.to_path_buf(), Kind::System)]
    }

    #[test]
    fn completed_dns_wakes_without_waiting_for_a_timer() {
        let mut watcher = Watcher::new().unwrap();
        let notify = watcher.dns_notifier();
        let worker = std::thread::spawn(notify);
        let wake = watcher.wait(Duration::from_secs(3));
        worker.join().unwrap();
        assert_eq!(wake, Wake { control: true, ..Wake::default() });
    }

    #[test]
    fn an_in_place_edit_wakes_within_a_second() {
        let dir = temp_dir("edit");
        let file = dir.join("hosts");
        fs::write(&file, "127.0.0.1 localhost\n").unwrap();
        let mut watcher = Watcher::new().unwrap();
        watcher.sync(&wanted(&dir, &file));
        assert_eq!(watcher.watching(), 2);
        let target = file.clone();
        let writer = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            use std::io::Write;
            let mut handle = fs::OpenOptions::new().append(true).open(&target).unwrap();
            handle.write_all(b"0.0.0.0 example.com\n").unwrap();
        });
        let started = Instant::now();
        let wake = watcher.wait(Duration::from_secs(30));
        writer.join().unwrap();
        assert!(wake.system);
        assert!(started.elapsed() < Duration::from_secs(1), "took {:?}", started.elapsed());
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn an_atomic_replace_wakes_and_is_watched_again() {
        let dir = temp_dir("replace");
        let file = dir.join("hosts");
        fs::write(&file, "a\n").unwrap();
        let mut watcher = Watcher::new().unwrap();
        watcher.sync(&wanted(&dir, &file));
        let temporary = dir.join("hosts.tmp");
        fs::write(&temporary, "b\n").unwrap();
        // The temporary file's creation may already have queued an event. Drain it.
        let _ = watcher.wait(Duration::from_secs(1));
        fs::rename(&temporary, &file).unwrap();
        let wake = watcher.wait(Duration::from_secs(30));
        assert!(wake.system);
        watcher.sync(&wanted(&dir, &file));
        assert_eq!(watcher.watching(), 2);
        fs::write(&file, "c\n").unwrap();
        assert!(watcher.wait(Duration::from_secs(30)).system);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn missing_control_directory_can_be_watched_after_recreation() {
        let dir = temp_dir("missing");
        let folder = dir.join("user");
        let paths = [(folder.clone(), Kind::Control)];
        let mut watcher = Watcher::new().unwrap();
        assert!(!watcher.sync(&paths));
        fs::create_dir(&folder).unwrap();
        assert!(watcher.sync(&paths));
        fs::write(folder.join("block-hold"), "pause").unwrap();
        assert!(watcher.wait(Duration::from_secs(2)).control);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn user_edits_are_distinct_from_session_edits_and_watch_loss() {
        let dir = temp_dir("user-events");
        let user = dir.join("user");
        fs::create_dir(&user).unwrap();
        let mut watcher = Watcher::new().unwrap();
        let paths = [(dir.clone(), Kind::Control), (user.clone(), Kind::User)];
        assert!(watcher.sync(&paths));
        fs::write(user.join("sessions.json"), "history").unwrap();
        assert_eq!(watcher.wait(Duration::from_secs(2)), Wake { user: true, ..Wake::default() });
        fs::write(user.join("block-hold"), "pause").unwrap();
        fs::write(dir.join("session.json"), "new").unwrap();
        let wake = watcher.wait(Duration::from_secs(2));
        assert!(wake.control && wake.user);
        fs::remove_dir_all(&user).unwrap();
        assert!(watcher.wait(Duration::from_secs(2)).control);
        assert!(!watcher.sync(&paths));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn control_events_are_separate_and_the_timer_fires() {
        let dir = temp_dir("control");
        let mut watcher = Watcher::new().unwrap();
        watcher.sync(&[(dir.clone(), Kind::Control)]);
        let target = dir.join("block-hold");
        let writer = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            fs::write(target, "pause").unwrap();
        });
        let wake = watcher.wait(Duration::from_secs(30));
        writer.join().unwrap();
        assert_eq!(wake, Wake { control: true, ..Wake::default() });
        let started = Instant::now();
        assert_eq!(watcher.wait(Duration::from_secs(1)), Wake::default());
        assert!(started.elapsed() >= Duration::from_millis(900) && started.elapsed() < Duration::from_secs(3));
        fs::remove_dir_all(&dir).unwrap();
    }
}
