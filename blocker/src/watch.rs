//! A kqueue wait for the block daemon. It wakes on changes to the files the block protects,
//! on the approval proof, on session edits, or when a timer runs out. The timer uses the
//! continuous clock, so a block that ends while the Mac sleeps clears as soon as it wakes.

use std::collections::HashMap;
use std::ffi::CString;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// Which part of the daemon an event concerns.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Kind {
    /// Hosts, pf.conf, the anchor, or their folders. These need a full check.
    System,
    /// The session file or the approval proof. These need only the cheap checks.
    Control,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Wake {
    pub system: bool,
    pub control: bool,
}

struct Watch {
    path: PathBuf,
    kind: Kind,
    fd: i32,
}

pub struct Watcher {
    kq: i32,
    watches: HashMap<PathBuf, Watch>,
}

const TIMER_ID: usize = 1;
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
        Ok(Self { kq, watches: HashMap::new() })
    }

    /// Watches exactly `wanted`. Paths that don't exist yet are skipped; their folder
    /// should be in the list so that their creation wakes the daemon.
    pub fn sync(&mut self, wanted: &[(PathBuf, Kind)]) {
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
        if !self.collect(&mut wake, fallback) {
            return wake;
        }
        let until = Instant::now() + COALESCE;
        loop {
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() || !self.collect(&mut wake, Some(left)) {
                break;
            }
        }
        if continuous {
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
        let count = unsafe { libc::kevent(self.kq, std::ptr::null(), 0, events.as_mut_ptr(), events.len() as i32, pointer) };
        if count <= 0 {
            return false;
        }
        let mut file_event = false;
        let mut gone = Vec::new();
        for item in &events[..count as usize] {
            if item.filter != libc::EVFILT_VNODE {
                continue;
            }
            let Some(watch) = self.watches.values().find(|watch| watch.fd as usize == item.ident) else { continue };
            file_event = true;
            match watch.kind {
                Kind::System => wake.system = true,
                Kind::Control => wake.control = true,
            }
            // A replaced file keeps the old inode open. Reopen it on the next sync.
            if item.fflags & (libc::NOTE_DELETE | libc::NOTE_RENAME | libc::NOTE_REVOKE) != 0 {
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
            libc::kevent(self.kq, changes.as_ptr(), changes.len() as i32, std::ptr::null_mut(), 0, std::ptr::null())
        };
        result >= 0
    }
}

impl Drop for Watcher {
    fn drop(&mut self) {
        for watch in self.watches.values() {
            unsafe { libc::close(watch.fd) };
        }
        unsafe { libc::close(self.kq) };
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
    fn control_events_are_separate_and_the_timer_fires() {
        let dir = temp_dir("control");
        let mut watcher = Watcher::new().unwrap();
        watcher.sync(&[(dir.clone(), Kind::Control)]);
        let target = dir.join("block-approval");
        let writer = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            fs::write(target, "proof").unwrap();
        });
        let wake = watcher.wait(Duration::from_secs(30));
        writer.join().unwrap();
        assert_eq!(wake, Wake { system: false, control: true });
        let started = Instant::now();
        assert_eq!(watcher.wait(Duration::from_secs(1)), Wake::default());
        assert!(started.elapsed() >= Duration::from_millis(900) && started.elapsed() < Duration::from_secs(3));
        fs::remove_dir_all(&dir).unwrap();
    }
}
