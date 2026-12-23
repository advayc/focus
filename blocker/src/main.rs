mod dns;
mod watch;

use std::borrow::Cow;
use std::env;
use std::fs;
use std::io::{ErrorKind, Read, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt, chown};
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use focus_block::{
    ANCHOR_FILE, DAEMON_LABEL, DAEMON_PLIST, DEFAULT_HOSTS, HOSTS_FILE, LIBEXEC, PF_CONF, RETRY_SECS, SESSION_PATH,
    VPN_HOST_FILES, BlockHold, Blocklist, HoldRequest, Plan, blocked_apps, dns_due, hosts_block_present, load_blocklist_str,
    new_kill_ips, next_wake, parse_hold_request, pf_anchor_present, render_hosts, run_self_test, splice_pf_conf,
};
use serde::{Deserialize, Serialize};
use watch::{Kind, Watcher};

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    blocklist: Option<String>,
    end: Option<u64>,
    status: Option<String>,
    uid: Option<u32>,
    gid: Option<u32>,
    /// Seconds to add while a block is paused. Ignored otherwise.
    #[serde(default)]
    add: Option<u64>,
}

impl Session {
    fn hold(&self) -> BlockHold {
        BlockHold { end: self.end, paused: self.paused, remaining: self.paused_remaining }
    }

    fn apply_hold(&mut self, hold: BlockHold) {
        self.end = hold.end;
        self.paused = hold.paused;
        self.paused_remaining = hold.remaining;
    }
}

fn read_user_file(path: &Path, uid: u32, max_len: usize) -> Option<String> {
    let file = fs::OpenOptions::new().read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path).ok()?;
    let metadata = file.metadata().ok()?;
    if !metadata.is_file() || metadata.uid() != uid || metadata.len() == 0 || metadata.len() > max_len as u64 {
        return None;
    }
    let mut text = String::new();
    file.take(max_len as u64 + 1).read_to_string(&mut text).ok()?;
    (text.len() <= max_len).then_some(text)
}

/// Reads a pause or resume written by the signed-in user, then removes it.
/// The file cannot carry a duration. The daemon is the only thing that stores remaining time.
fn take_hold_request(session: &Session) -> Option<HoldRequest> {
    let path = Path::new(&session.status_path).with_file_name("block-hold");
    let text = read_user_file(&path, session.uid, 32)?;
    // Drop a leftover request so the next block does not start paused.
    let fresh = fs::metadata(&path).ok().and_then(|meta| meta.modified().ok()).and_then(|modified| {
        modified.duration_since(UNIX_EPOCH).ok().map(|age| now_secs().saturating_sub(age.as_secs()) <= 30)
    }).unwrap_or(false);
    let _ = fs::remove_file(&path);
    if !fresh { return None }
    parse_hold_request(&text)
}

#[derive(Debug, Serialize, Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
struct Session {
    end: u64,
    entries: Vec<String>,
    apps: Vec<String>,
    allowlist: bool,
    allow_local_networks: bool,
    common_subdomains: bool,
    pf_token: Option<String>,
    uid: u32,
    gid: u32,
    status_path: String,
    allowlist_flushed: bool,
    /// Only a new session known to have skipped setup may skip normal cleanup.
    #[serde(default, skip_serializing_if = "is_false")]
    skipped_network_setup: bool,
    /// The rules last applied. Sessions written by older versions have none and plan again.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    plan: Option<Plan>,
    /// When `plan` last looked the blocked hosts up, in Unix seconds.
    #[serde(default)]
    resolved_at: u64,
    /// The countdown is frozen. The block stays on, and `end` is still the committed end.
    #[serde(default)]
    paused: bool,
    /// Seconds left when the block was paused.
    #[serde(default)]
    paused_remaining: u64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct StatusFile<'a> {
    running: bool,
    end: Option<u64>,
    apps: Cow<'a, [String]>,
    error: Option<String>,
    #[serde(skip_serializing_if = "is_false")]
    paused: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    remaining: Option<u64>,
}

fn is_false(value: &bool) -> bool {
    !*value
}

fn main() {
    let mut args = env::args().skip(1);
    let command = args.next().unwrap_or_default();
    let result = match command.as_str() {
        "self-test" => run_self_test(),
        "rules" => print_rules(&args.collect::<Vec<_>>()),
        "start" => privileged("start", &args.collect::<Vec<_>>()),
        "extend" => privileged("extend", &args.collect::<Vec<_>>()),
        "clear" => privileged("clear", &args.collect::<Vec<_>>()),
        "daemon" => privileged("daemon", &Vec::new()),
        "status" => print_status(),
        _ => Err("Usage: focus-block self-test | rules --blocklist FILE | start --request FILE | extend --request FILE | clear [--emergency] | daemon | status".into()),
    };
    if let Err(error) = result {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

fn print_rules(args: &[String]) -> Result<(), String> {
    let path = flag(args, "--blocklist").ok_or("rules needs --blocklist")?;
    let list = read_blocklist(Path::new(&path))?;
    let built = dns::build(&list, None)?;
    println!("# hosts");
    for domain in &built.domains {
        println!("0.0.0.0\t{domain}");
    }
    println!("# apps");
    for app in &built.apps {
        println!("app:{app}");
    }
    println!("# packet filter");
    println!("{}", built.rules);
    Ok(())
}

fn print_status() -> Result<(), String> {
    if let Some(session) = read_session()? {
        println!("{}", serde_json::to_string(&session).map_err(|error| error.to_string())?);
    } else {
        println!("{{\"running\":false}}");
    }
    Ok(())
}

fn privileged(command: &str, args: &[String]) -> Result<(), String> {
    if unsafe { geteuid() } != 0 {
        return Err("Focus needs an administrator to change the block. Approve the password prompt and try again.".into());
    }
    // The daemon stays running and takes the lock only while it changes something.
    if command == "daemon" {
        return daemon();
    }
    let _lock = Lock::acquire()?;
    match command {
        "start" => start(args),
        "extend" => extend(args),
        "clear" => clear(args.iter().any(|arg| arg == "--emergency")),
        _ => Err("Unknown command.".into()),
    }
}

fn start(args: &[String]) -> Result<(), String> {
    let request = read_request(args)?;
    let blocklist_path = request.blocklist.ok_or("The block request did not include a blocklist.")?;
    let end = request.end.ok_or("The block request did not include an end time.")?;
    let status_path = request.status.ok_or("The block request did not include a status file.")?;
    let uid = request.uid.ok_or("The block request did not include the user id.")?;
    let gid = request.gid.unwrap_or(uid);
    if end <= now_secs() {
        return Err("Choose a block that ends in the future.".into());
    }
    let list = read_blocklist(Path::new(&blocklist_path))?;
    let built = dns::build(&list, None)?;
    let resolved_at = now_secs();
    if end <= resolved_at {
        return Err("The block ended while resolving websites.".into());
    }
    if let Some(previous) = read_session()? {
        if previous.hold().still_blocking(resolved_at) {
            return Err("A focus block is already running.".into());
        }
        clear(false)?;
    }
    install_libexec()?;
    let mut session = Session {
        end,
        entries: list.entries,
        apps: list.apps,
        allowlist: list.allowlist,
        allow_local_networks: list.allow_local_networks,
        common_subdomains: list.common_subdomains,
        pf_token: None,
        uid,
        gid,
        status_path,
        allowlist_flushed: false,
        skipped_network_setup: false,
        plan: None,
        resolved_at,
        paused: false,
        paused_remaining: 0,
    };
    session.skipped_network_setup = !network_block(&session);
    if !session.skipped_network_setup {
        apply(&mut session, &built, None, true)?;
    }
    session.plan = Some(built);
    write_session(&session)?;
    write_status(&session, true)?;
    if let Err(error) = install_daemon() {
        let _ = clear(true);
        return Err(error);
    }
    Ok(())
}

fn extend(args: &[String]) -> Result<(), String> {
    let request = read_request(args)?;
    let mut session = read_session()?.ok_or("There is no block to extend.")?;
    let hold = session.hold();
    if session.paused {
        let add = request.add.ok_or("Choose how many minutes to add.")?;
        let next = hold.extend(add)?;
        session.paused_remaining = next.remaining;
        write_session(&session)?;
        write_status(&session, true)?;
        return Ok(());
    }
    let end = request.end.ok_or("Choose how many minutes to add.")?;
    if session.end <= now_secs() {
        return Err("This block has ended. Start a new block.".into());
    }
    if end <= session.end {
        return Err("Extensions have to move the end later.".into());
    }
    session.end = end;
    write_session(&session)?;
    write_status(&session, true)?;
    Ok(())
}

type Refresh = (Blocklist, Result<Plan, String>);

#[derive(Default)]
struct DaemonState {
    last_verify: u64,
    user_files: Option<UserFiles>,
    // The persisted timestamp and the last refresh attempt for that plan.
    // Avoid rewriting the entire session just to advance a timestamp.
    last_refresh: Option<(u64, u64)>,
    pending: Option<mpsc::Receiver<Refresh>>,
}

/// Keep only the small public status between passes, not the DNS answers and PF rules.
struct UserFiles {
    status: PathBuf,
    uid: u32,
    expected: String,
}

impl UserFiles {
    fn unchanged(&self) -> bool {
        matches!(fs::symlink_metadata(self.status.with_file_name("block-hold")), Err(e) if e.kind() == ErrorKind::NotFound)
            && read_user_file(&self.status, self.uid, self.expected.len()).as_deref() == Some(&self.expected)
    }
}

impl DaemonState {
    fn refreshed_at(&self, stored: u64) -> u64 {
        match self.last_refresh {
            Some((stamp, checked)) if stamp == stored => checked,
            _ => stored,
        }
    }

    fn start_refresh(&mut self, mut session: Session, watcher: &Watcher) -> Result<(), String> {
        let previous = session.plan.take();
        let list = session.into_list();
        let notify = watcher.dns_notifier();
        let (tx, rx) = mpsc::channel();
        thread::Builder::new().spawn(move || {
            let result = dns::build(&list, previous.as_ref());
            if tx.send((list, result)).is_ok() {
                notify();
            }
        }).map_err(|error| format!("Could not schedule DNS: {error}"))?;
        self.pending = Some(rx);
        Ok(())
    }

    fn finished_refresh(&mut self, session: &Session) -> Option<Result<Plan, String>> {
        let result = self.pending.as_ref()?.try_recv();
        if matches!(result, Err(mpsc::TryRecvError::Empty)) {
            return None;
        }
        self.pending = None;
        match result {
            Ok((list, result)) if session.matches_list(&list) => Some(result),
            Ok(_) => None,
            Err(_) => Some(Err("The DNS worker stopped.".into())),
        }
    }
}

fn network_block(session: &Session) -> bool {
    session.allowlist
        || session.pf_token.is_some()
        || session.entries.iter().any(|raw| !raw.trim().starts_with("app:"))
        || session.plan.as_ref().is_some_and(|p| !p.rules.is_empty() || !p.domains.is_empty())
}

impl Session {
    fn into_list(self) -> Blocklist {
        Blocklist {
            entries: self.entries,
            apps: self.apps,
            allowlist: self.allowlist,
            allow_local_networks: self.allow_local_networks,
            common_subdomains: self.common_subdomains,
        }
    }

    fn matches_list(&self, list: &Blocklist) -> bool {
        self.entries == list.entries
            && self.apps == list.apps
            && self.allowlist == list.allowlist
            && self.allow_local_networks == list.allow_local_networks
            && self.common_subdomains == list.common_subdomains
    }
}

/// Folders catch atomic replacements and files that appear later. The files themselves
/// catch in-place edits.
fn watch_paths(session: &Session) -> Vec<(PathBuf, Kind)> {
    let mut paths = vec![(Path::new(SESSION_PATH).parent().unwrap_or(Path::new("/")).to_path_buf(), Kind::Control)];
    if let Some(folder) = Path::new(&session.status_path).parent() {
        paths.push((folder.to_path_buf(), Kind::User));
    }
    if network_block(session) {
        let mut system = vec![PathBuf::from(HOSTS_FILE), PathBuf::from(PF_CONF), PathBuf::from(ANCHOR_FILE)];
        system.extend(VPN_HOST_FILES.iter().map(PathBuf::from));
        let mut folders: Vec<PathBuf> = system.iter().filter_map(|path| path.parent().map(Path::to_path_buf)).collect();
        folders.sort();
        folders.dedup();
        paths.extend(folders.into_iter().chain(system).map(|path| (path, Kind::System)));
    }
    paths
}

/// Sleep in kqueue until a file event, a scheduled check, or the end of a block.
fn daemon() -> Result<(), String> {
    let mut watcher = Watcher::new()?;
    let mut state = DaemonState::default();
    let mut verify = true;
    loop {
        let wake_at = match daemon_pass(&mut state, &mut watcher, verify) {
            Ok(None) => return Ok(()),
            Ok(Some(wake_at)) => wake_at,
            Err(error) => {
                eprintln!("{error}");
                now_secs() + RETRY_SECS
            }
        };
        let woke = loop {
            let wake = watcher.wait(Duration::from_secs(wake_at.saturating_sub(now_secs())));
            // An archive save or our own status write need not lock and decode the
            // entire block. Never skip a simultaneous session, DNS or system event.
            if wake.user && !wake.control && !wake.system
                && state.user_files.as_ref().is_some_and(UserFiles::unchanged)
                && now_secs() < wake_at
            {
                continue;
            }
            break wake;
        };
        // A control event can coincide with a timer. In that case both need servicing.
        verify = woke.system || !(woke.control || woke.user) || now_secs() >= wake_at;
    }
}

fn daemon_pass(state: &mut DaemonState, watcher: &mut Watcher, verify: bool) -> Result<Option<u64>, String> {
    state.user_files = None;
    let _lock = Lock::acquire()?;
    let Some(mut session) = read_session()? else { return Ok(None) };
    let paths = watch_paths(&session);
    let watching_controls = watcher.sync(&paths);
    let now = now_secs();
    let mut dirty = false;
    if let Some(request) = take_hold_request(&session) {
        match session.hold().apply(request, now) {
            Ok(next) => {
                if next != session.hold() {
                    session.apply_hold(next);
                    dirty = true;
                }
            }
            Err(error) => eprintln!("{error}"),
        }
    }
    if !session.hold().still_blocking(now) {
        clear(false)?;
        return Ok(None);
    }
    let network = network_block(&session);
    let mut checked = state.refreshed_at(session.resolved_at);
    let fresh = if let Some(result) = state.finished_refresh(&session) {
        checked = now;
        match result {
            Ok(plan) => Some(plan),
            Err(error) if session.plan.is_some() => {
                eprintln!("Could not refresh the block rules: {error}");
                None
            }
            Err(error) => return Err(error),
        }
    } else {
        None
    };
    let previous = session.plan.take();
    let changed = fresh.is_some() && fresh != previous;
    if let Some(built) = fresh.as_ref().or(previous.as_ref()) {
        if network && (verify || changed) {
            let token = session.pf_token.clone();
            apply(&mut session, built, previous.as_ref(), false)?;
            dirty |= session.pf_token != token;
        }
    }
    session.plan = fresh.or(previous);
    if verify {
        state.last_verify = now;
    }
    if dirty || changed {
        session.resolved_at = checked;
        write_session(&session)?;
    }
    state.last_refresh = Some((session.resolved_at, checked));
    let expected = write_status(&session, true)?;
    if watching_controls {
        state.user_files = Some(UserFiles { status: session.status_path.clone().into(), uid: session.uid, expected });
    } else {
        // The status write can recreate a deleted user directory.
        watcher.sync(&paths);
    }

    // A paused block's committed end may be in the past. Never wake on it.
    let end = if session.paused { u64::MAX } else { session.end };
    let dns = network && session.plan.as_ref().is_some_and(Plan::needs_dns);
    if state.pending.is_none() && (session.plan.is_none() || (dns && dns_due(now, checked))) {
        // Keep responding to expiration, holds and file changes while DNS is slow.
        state.start_refresh(session, watcher)?;
    }
    let pending = state.pending.is_some();
    let resolve = (dns && !pending).then_some(checked);
    let wake = next_wake(now, end, resolve, state.last_verify);
    // Cover a lost worker signal or a control request written while reattaching.
    Ok(Some(if pending || !watching_controls { wake.min(now + RETRY_SECS) } else { wake }))
}

fn needs_network_cleanup(session: Option<&Session>, emergency: bool) -> bool {
    emergency || session.is_none_or(|s| !s.skipped_network_setup || network_block(s))
}

fn clear(emergency: bool) -> Result<(), String> {
    let session = read_session()?;
    if let Some(session) = &session {
        if !emergency && (session.paused || session.end > now_secs()) {
            return Err(format!(
                "This block stays on until it ends. Recovery, if the timer itself is wrong: sudo {} clear --emergency",
                LIBEXEC
            ));
        }
    }
    // Normal app-only sessions never install network files. An explicit recovery
    // must still be able to remove stale rules even when the session is missing.
    if needs_network_cleanup(session.as_ref(), emergency) {
        clear_network()?;
    }
    if let Some(session) = &session {
        if let Some(token) = &session.pf_token {
            let _ = Command::new("/sbin/pfctl").args(["-X", token]).status();
        }
        write_status(session, false)?;
        fs::remove_file(SESSION_PATH).map_err(|error| format!("Could not remove the finished block: {error}"))?;
    }
    let _ = fs::remove_file(DAEMON_PLIST);
    // When the daemon calls clear, bootout can terminate this process.
    let _ = Command::new("/bin/launchctl").args(["bootout", &format!("system/{DAEMON_LABEL}")]).status();
    Ok(())
}

fn clear_network() -> Result<(), String> {
    let mut hosts_saved = Vec::new();
    let pf_saved = fs::read_to_string(PF_CONF).ok();
    let anchor_saved = fs::read_to_string(ANCHOR_FILE).ok();
    let hosts_result = write_host_files(&[], &mut hosts_saved);
    let pf_result = remove_anchor();
    if hosts_result.is_err() || pf_result.is_err() {
        restore_hosts(&hosts_saved);
        if let Some(text) = pf_saved {
            let _ = atomic_write(Path::new(PF_CONF), &text);
        }
        if let Some(text) = anchor_saved {
            let _ = atomic_write(Path::new(ANCHOR_FILE), &text);
        }
        return Err(hosts_result.err().or(pf_result.err()).unwrap_or_else(|| "Could not clear the block.".into()));
    }
    Ok(())
}

fn apply(session: &mut Session, built: &Plan, previous: Option<&Plan>, initial: bool) -> Result<(), String> {
    let mut hosts_saved = Vec::new();
    let pf_saved = fs::read_to_string(PF_CONF).map_err(|error| format!("Could not read {PF_CONF}: {error}"))?;
    let anchor_saved = fs::read_to_string(ANCHOR_FILE).ok();
    let previous_token = session.pf_token.clone();
    if let Err(error) = install_files(session, built, previous, initial, &pf_saved, anchor_saved.as_deref(), &mut hosts_saved) {
        restore_hosts(&hosts_saved);
        let _ = atomic_write(Path::new(PF_CONF), &pf_saved);
        let _ = atomic_write(Path::new(ANCHOR_FILE), anchor_saved.as_deref().unwrap_or_default());
        if session.pf_token != previous_token {
            if let Some(token) = session.pf_token.take() {
                let _ = Command::new("/sbin/pfctl").args(["-X", &token]).status();
            }
        }
        return Err(error);
    }
    Ok(())
}

fn install_files(
    session: &mut Session,
    built: &Plan,
    previous: Option<&Plan>,
    initial: bool,
    original_pf: &str,
    original_anchor: Option<&str>,
    hosts_saved: &mut Vec<(PathBuf, String)>,
) -> Result<(), String> {
    let hosts_changed = write_host_files(&built.domains, hosts_saved)?;
    if hosts_changed {
        let _ = Command::new("/usr/bin/dscacheutil").arg("-flushcache").status();
        let _ = Command::new("/usr/bin/killall").args(["-HUP", "mDNSResponder"]).status();
    }
    if built.rules.is_empty() {
        if initial && pf_anchor_present(original_pf) {
            remove_anchor()?;
        }
        return Ok(());
    }
    let anchor_changed = original_anchor != Some(built.rules.as_str());
    if anchor_changed {
        atomic_write(Path::new(ANCHOR_FILE), &built.rules)?;
    }
    let next_pf = splice_pf_conf(original_pf, true)?;
    let pf_changed = next_pf != original_pf;
    if pf_changed {
        atomic_write(Path::new(PF_CONF), &next_pf)?;
    }
    if session.pf_token.is_none() {
        session.pf_token = Some(enable_pf()?);
    }
    if initial || anchor_changed || pf_changed {
        reload_pf()?;
        // Someone edited the rules on disk, so connections opened meanwhile need a reset.
        // A DNS refresh only adds addresses, and only those need it.
        let tampered = pf_changed
            || match previous {
                Some(previous) => original_anchor != Some(previous.rules.as_str()),
                None => true,
            };
        let added;
        let kill = match previous {
            Some(previous) if !initial && !tampered => {
                added = new_kill_ips(&previous.kill_ips, &built.kill_ips);
                &added
            }
            _ => &built.kill_ips,
        };
        for address in kill.iter().take(400) {
            let _ = Command::new("/sbin/pfctl").args(["-k", address]).status();
        }
        if session.allowlist && initial && !session.allowlist_flushed {
            let _ = Command::new("/sbin/pfctl").args(["-F", "states"]).status();
            session.allowlist_flushed = true;
        }
    }
    Ok(())
}

fn enable_pf() -> Result<String, String> {
    let output = Command::new("/sbin/pfctl").args(["-E"]).output().map_err(|error| format!("Could not enable the packet filter: {error}"))?;
    let text = format!("{}{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
    for line in text.lines() {
        if let Some(token) = line.trim().strip_prefix("Token : ") {
            return Ok(token.trim().to_string());
        }
    }
    if output.status.success() {
        return Err("The packet filter enabled without a release token, so Focus left it unchanged.".into());
    }
    Err(format!("Could not enable the packet filter: {}", text.trim()))
}

fn reload_pf() -> Result<(), String> {
    let output = Command::new("/sbin/pfctl").args(["-f", PF_CONF]).output().map_err(|error| format!("Could not load packet filter rules: {error}"))?;
    if output.status.success() {
        return Ok(());
    }
    let text = format!("{}{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
    Err(format!("Could not load packet filter rules: {}", text.trim()))
}

fn remove_anchor() -> Result<(), String> {
    let original = fs::read_to_string(PF_CONF).map_err(|error| format!("Could not read {PF_CONF}: {error}"))?;
    let next = splice_pf_conf(&original, false)?;
    if next != original {
        atomic_write(Path::new(PF_CONF), &next)?;
        reload_pf()?;
    }
    let _ = atomic_write(Path::new(ANCHOR_FILE), "# Focus anchor is idle\n");
    let _ = Command::new("/sbin/pfctl").args(["-a", "local.focus", "-F", "all"]).status();
    Ok(())
}

/// Keep the original text only for files we actually change. A normal verification
/// reads each hosts file once and never rewrites it on an unrelated PF failure.
fn write_host_files(domains: &[String], saved: &mut Vec<(PathBuf, String)>) -> Result<bool, String> {
    for path in host_targets() {
        let original = match fs::read_to_string(&path) {
            Ok(text) => text,
            Err(error) if error.kind() == ErrorKind::NotFound && path == Path::new(HOSTS_FILE) => DEFAULT_HOSTS.to_string(),
            Err(error) if error.kind() == ErrorKind::NotFound => continue,
            Err(error) => return Err(format!("Could not read {}: {error}", path.display())),
        };
        if domains.is_empty() && !hosts_block_present(&original) {
            continue;
        }
        let next = render_hosts(&original, domains);
        if next != original {
            atomic_write(&path, &next)?;
            saved.push((path, original));
        }
    }
    Ok(!saved.is_empty())
}

fn host_targets() -> Vec<PathBuf> {
    let mut paths = vec![PathBuf::from(HOSTS_FILE)];
    for path in VPN_HOST_FILES {
        if Path::new(path).exists() {
            paths.push(PathBuf::from(path));
        }
    }
    paths
}

fn restore_hosts(saved: &[(PathBuf, String)]) {
    for (path, text) in saved {
        let _ = atomic_write(path, text);
    }
}

fn install_libexec() -> Result<(), String> {
    let current = env::current_exe().map_err(|error| format!("Could not find focus-block: {error}"))?;
    if current == Path::new(LIBEXEC) {
        return Ok(());
    }
    if let Some(parent) = Path::new(LIBEXEC).parent() {
        fs::create_dir_all(parent).map_err(|error| format!("Could not create {}: {error}", parent.display()))?;
    }
    // An existing copy may belong to the login user. Replace it with a fresh
    // root-owned file before launchd can execute it.
    let temporary = Path::new(LIBEXEC).with_extension(format!("new-{}", std::process::id()));
    let mut destination = fs::OpenOptions::new().write(true).create_new(true).mode(0o600)
        .open(&temporary).map_err(|error| format!("Could not stage focus-block: {error}"))?;
    let result = (|| -> std::io::Result<()> {
        std::io::copy(&mut fs::File::open(&current)?, &mut destination)?;
        destination.set_permissions(fs::Permissions::from_mode(0o755))?;
        destination.sync_all()?;
        fs::rename(&temporary, LIBEXEC)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result.map_err(|error| format!("Could not install focus-block: {error}"))
}

fn install_daemon() -> Result<(), String> {
    let plist = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>{DAEMON_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>{LIBEXEC}</string>
    <string>daemon</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key>
  <dict><key>SuccessfulExit</key><false/></dict>
</dict></plist>
"#
    );
    if let Some(parent) = Path::new(DAEMON_PLIST).parent() {
        fs::create_dir_all(parent).map_err(|error| format!("Could not create {}: {error}", parent.display()))?;
    }
    atomic_write(Path::new(DAEMON_PLIST), &plist)?;
    let _ = Command::new("/bin/launchctl").args(["bootout", &format!("system/{DAEMON_LABEL}")]).status();
    let status = Command::new("/bin/launchctl")
        .args(["bootstrap", "system", DAEMON_PLIST])
        .status()
        .map_err(|error| format!("Could not start the block service: {error}"))?;
    if status.success() {
        Ok(())
    } else {
        Err("Could not start the block service.".into())
    }
}

fn write_session(session: &Session) -> Result<(), String> {
    if let Some(parent) = Path::new(SESSION_PATH).parent() {
        fs::create_dir_all(parent).map_err(|error| format!("Could not create {}: {error}", parent.display()))?;
    }
    let text = serde_json::to_string(session).map_err(|error| error.to_string())?;
    atomic_write(Path::new(SESSION_PATH), &text)?;
    let _ = fs::set_permissions(SESSION_PATH, fs::Permissions::from_mode(0o600));
    Ok(())
}

fn read_session() -> Result<Option<Session>, String> {
    match fs::read_to_string(SESSION_PATH) {
        Ok(text) => serde_json::from_str(&text).map(Some).map_err(|error| format!("The saved block could not be read: {error}")),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(format!("The saved block could not be read: {error}")),
    }
}

fn status_for(session: &Session, running: bool) -> StatusFile<'_> {
    StatusFile {
        running,
        end: if running { Some(session.end) } else { None },
        apps: match (running, &session.plan) {
            (false, _) => Cow::Borrowed(&[]),
            (true, Some(built)) => Cow::Borrowed(&built.apps),
            (true, None) => Cow::Owned(blocked_apps(&session.entries, &session.apps)),
        },
        error: None,
        paused: running && session.paused,
        remaining: if running && session.paused { Some(session.paused_remaining) } else { None },
    }
}

fn write_status(session: &Session, running: bool) -> Result<String, String> {
    let status = status_for(session, running);
    let path = Path::new(&session.status_path);
    let text = serde_json::to_string(&status).map_err(|error| error.to_string())?;
    // Unchanged daemon refreshes should not churn the status file or wake the app.
    if read_user_file(path, session.uid, text.len()).as_deref() == Some(text.as_str()) {
        return Ok(text);
    }
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|error| format!("Could not create {}: {error}", parent.display()))?;
    }
    atomic_write(path, &text)?;
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o644));
    let _ = chown(path, Some(session.uid), Some(session.gid));
    Ok(text)
}

fn read_request(args: &[String]) -> Result<Request, String> {
    let path = flag(args, "--request").ok_or("The request file is missing.")?;
    let text = fs::read_to_string(&path).map_err(|error| format!("Could not read the block request: {error}"))?;
    serde_json::from_str(&text).map_err(|error| format!("Could not read the block request: {error}"))
}

fn read_blocklist(path: &Path) -> Result<Blocklist, String> {
    let text = fs::read_to_string(path).map_err(|error| format!("Could not read the blocklist: {error}"))?;
    load_blocklist_str(&text)
}

fn flag(args: &[String], name: &str) -> Option<String> {
    args.iter().position(|arg| arg == name).and_then(|index| args.get(index + 1)).cloned()
}

fn atomic_write(path: &Path, text: &str) -> Result<(), String> {
    let tmp = path.with_extension(format!("focus-{}", std::process::id()));
    {
        let mut file = fs::File::create(&tmp).map_err(|error| format!("Could not write {}: {error}", path.display()))?;
        file.write_all(text.as_bytes()).map_err(|error| format!("Could not write {}: {error}", path.display()))?;
        file.sync_all().ok();
    }
    fs::rename(&tmp, path).map_err(|error| {
        let _ = fs::remove_file(&tmp);
        format!("Could not replace {}: {error}", path.display())
    })
}

fn now_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|duration| duration.as_secs()).unwrap_or(0)
}

struct Lock {
    file: fs::File,
}

impl Lock {
    fn acquire() -> Result<Self, String> {
        if let Some(parent) = Path::new(SESSION_PATH).parent() {
            fs::create_dir_all(parent).map_err(|error| format!("Could not create {}: {error}", parent.display()))?;
        }
        let path = Path::new(SESSION_PATH).with_extension("lock");
        let file = fs::OpenOptions::new().create(true).truncate(false).read(true).write(true).open(&path).map_err(|error| format!("Could not lock the block: {error}"))?;
        let result = unsafe { flock(file.as_raw_fd(), LOCK_EX) };
        if result != 0 {
            return Err("Another block change is already running.".into());
        }
        Ok(Self { file })
    }
}

impl Drop for Lock {
    fn drop(&mut self) {
        unsafe { flock(self.file.as_raw_fd(), LOCK_UN) };
    }
}

const LOCK_EX: i32 = 2;
const LOCK_UN: i32 = 8;

unsafe extern "C" {
    fn geteuid() -> u32;
    fn flock(fd: i32, operation: i32) -> i32;
}


#[cfg(test)]
mod tests {
    use super::*;
    use focus_block::plan;

    fn sample_session() -> Session {
        Session {
            end: 2_000_000_000,
            entries: vec!["example.com".into()],
            apps: vec![],
            allowlist: false,
            allow_local_networks: true,
            common_subdomains: true,
            pf_token: Some("123".into()),
            uid: 501,
            gid: 20,
            status_path: "/Users/test/Library/Application Support/Focus Ledger/block-status.json".into(),
            allowlist_flushed: false,
            skipped_network_setup: false,
            plan: None,
            resolved_at: 0,
            paused: false,
            paused_remaining: 0,
        }
    }

    #[test]
    fn a_session_from_an_older_version_still_loads() {
        let old = r#"{"end":2000000000,"entries":["example.com"],"apps":[],"allowlist":false,"allowLocalNetworks":true,"commonSubdomains":true,"pfToken":null,"uid":501,"gid":20,"statusPath":"/tmp/s.json","allowlistFlushed":false,"approval":{"id":"legacy","commitment":"unused"}}"#;
        let session: Session = serde_json::from_str(old).unwrap();
        assert!(!serde_json::to_string(&session).unwrap().contains("approval"));
        assert!(session.plan.is_none());
        assert_eq!(session.resolved_at, 0);
        assert!(!session.paused && session.paused_remaining == 0);
    }

    #[test]
    fn local_status_preserves_pauses_and_uses_the_enforced_apps() {
        let mut session = sample_session();
        session.entries.push("app:com.example.Demo".into());
        session.apps = vec!["com.apple.finder".into()];
        assert_eq!(status_for(&session, true).apps.as_ref(), ["com.example.Demo"]);
        session.plan = Some(plan(&session.clone().into_list(), &|_| vec![]).unwrap());
        session.paused = true;
        session.paused_remaining = 60;
        let paused = serde_json::to_value(status_for(&session, true)).unwrap();
        assert_eq!(paused, serde_json::json!({
            "running": true, "end": session.end, "apps": ["com.example.Demo"],
            "error": null, "paused": true, "remaining": 60
        }));
        let finished = serde_json::to_value(status_for(&session, false)).unwrap();
        assert_eq!(finished, serde_json::json!({
            "running": false, "end": null, "apps": [], "error": null
        }));
    }

    #[test]
    fn legacy_app_blocks_and_emergency_clear_still_clean_up_network_files() {
        let mut session = sample_session();
        session.entries.clear();
        session.pf_token = None;
        assert!(needs_network_cleanup(Some(&session), false));
        session.skipped_network_setup = true;
        assert!(!needs_network_cleanup(Some(&session), false));
        assert!(needs_network_cleanup(Some(&session), true));
        assert!(needs_network_cleanup(None, true));
        session.pf_token = Some("123".into());
        assert!(needs_network_cleanup(Some(&session), false));
    }

    #[test]
    fn a_pending_refresh_does_not_block_holds_or_override_a_different_list() {
        let mut session = sample_session();
        let (tx, rx) = mpsc::channel();
        let mut state = DaemonState { pending: Some(rx), last_refresh: Some((50, 70)), ..DaemonState::default() };
        assert!(state.finished_refresh(&session).is_none());
        assert_eq!(state.refreshed_at(50), 70);
        assert_eq!(state.refreshed_at(90), 90);
        let list = session.clone().into_list();
        session.apply_hold(session.hold().apply(HoldRequest::Pause, session.end - 60).unwrap());
        assert!(session.matches_list(&list));
        tx.send((list, Err("stale".into()))).unwrap();
        session.entries = vec!["different.test".into()];
        assert!(state.finished_refresh(&session).is_none());
        assert!(state.pending.is_none());
    }

    #[test]
    fn identical_status_does_not_replace_the_file_or_wake_the_app() {
        let path = env::temp_dir().join(format!("focus-status-test-{}.json", std::process::id()));
        let mut session = sample_session();
        session.status_path = path.to_string_lossy().into_owned();
        session.uid = unsafe { libc::getuid() };
        session.gid = unsafe { libc::getgid() };
        write_status(&session, true).unwrap();
        let first = fs::metadata(&path).unwrap();
        write_status(&session, true).unwrap();
        let second = fs::metadata(&path).unwrap();
        assert_eq!(first.ino(), second.ino());
        assert_eq!(first.modified().unwrap(), second.modified().unwrap());
        write_status(&session, false).unwrap();
        let finished: serde_json::Value = serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(finished["running"], false);
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn history_writes_can_skip_the_plan_but_holds_and_damaged_status_cannot() {
        let dir = env::temp_dir().join(format!("focus-controls-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let status = dir.join("block-status.json");
        let mut session = sample_session();
        session.status_path = status.to_string_lossy().into_owned();
        session.uid = unsafe { libc::getuid() };
        session.gid = unsafe { libc::getgid() };
        let expected = write_status(&session, true).unwrap();
        let files = UserFiles { status: status.clone(), uid: session.uid, expected };
        fs::write(dir.join("sessions.json"), "history").unwrap();
        assert!(files.unchanged());
        fs::write(dir.join("block-hold"), "pause").unwrap();
        assert!(!files.unchanged());
        fs::remove_file(dir.join("block-hold")).unwrap();
        fs::write(&status, "bad").unwrap();
        assert!(!files.unchanged());
        fs::remove_file(&status).unwrap();
        assert!(!files.unchanged());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn the_stored_plan_round_trips() {
        let mut session = sample_session();
        session.plan = Some(plan(&session.clone().into_list(), &|_| vec!["203.0.113.10".into()]).unwrap());
        session.resolved_at = 1_700_000_000;
        let text = serde_json::to_string(&session).unwrap();
        let back: Session = serde_json::from_str(&text).unwrap();
        assert_eq!(back.plan, session.plan);
        assert_eq!(back.resolved_at, session.resolved_at);
    }

    #[test]
    fn the_daemon_watches_system_files_only_for_website_blocks() {
        let mut session = sample_session();
        let paths = watch_paths(&session);
        assert!(paths.contains(&(PathBuf::from("/Library/Application Support/Focus"), Kind::Control)));
        assert!(paths.contains(&(PathBuf::from("/Users/test/Library/Application Support/Focus Ledger"), Kind::User)));
        for path in ["/etc", "/etc/hosts", "/etc/pf.conf", "/etc/pf.anchors", "/etc/pf.anchors/local.focus"] {
            assert!(paths.contains(&(PathBuf::from(path), Kind::System)), "{path}");
        }
        assert_eq!(paths.iter().filter(|(path, _)| path == Path::new("/etc")).count(), 1);
        session.entries.clear();
        session.apps = vec!["com.example.App".into()];
        assert!(network_block(&session), "a packet filter token still needs cleanup");
        session.pf_token = None;
        assert!(watch_paths(&session).iter().all(|(_, kind)| *kind != Kind::System));
    }
}
