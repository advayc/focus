use std::env;
use std::fs;
use std::io::{ErrorKind, Read, Write};
use std::net::ToSocketAddrs;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt, chown};
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use focus_block::{
    ANCHOR_FILE, DAEMON_LABEL, DAEMON_PLIST, DEFAULT_HOSTS, HOSTS_FILE, LIBEXEC, PF_CONF, SESSION_PATH,
    VPN_HOST_FILES, Blocklist, Plan, hosts_block_present, load_blocklist_str, pf_anchor_present, plan,
    render_hosts, run_self_test, splice_pf_conf,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    blocklist: Option<String>,
    end: Option<u64>,
    status: Option<String>,
    uid: Option<u32>,
    gid: Option<u32>,
    approval: Option<ApprovalTicket>,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
struct ApprovalTicket {
    id: String,
    commitment: String,
}

fn is_hex(value: &str, length: usize) -> bool {
    value.len() == length && value.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn approval_matches(ticket: &ApprovalTicket, proof: &str) -> bool {
    is_hex(proof, 64) && format!("{:x}", Sha256::digest(proof.as_bytes())) == ticket.commitment
}

fn has_approved_stop(session: &Session) -> bool {
    let Some(ticket) = &session.approval else { return false };
    let path = Path::new(&session.status_path).with_file_name("block-approval");
    read_user_file(&path, session.uid, 64).is_some_and(|proof| approval_matches(ticket, &proof))
}

fn read_user_file(path: &Path, uid: u32, length: usize) -> Option<String> {
    let file = fs::OpenOptions::new().read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path).ok()?;
    let metadata = file.metadata().ok()?;
    if !metadata.is_file() || metadata.uid() != uid || metadata.len() != length as u64 {
        return None;
    }
    let mut text = String::new();
    file.take(length as u64 + 1).read_to_string(&mut text).ok()?;
    Some(text)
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
    approval: Option<ApprovalTicket>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct StatusFile {
    running: bool,
    end: Option<u64>,
    apps: Vec<String>,
    error: Option<String>,
    approval_id: Option<String>,
    approved_stop: bool,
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
    let built = plan(&list, &resolve_host)?;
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
    match fs::read_to_string(SESSION_PATH) {
        Ok(text) => {
            println!("{text}");
            Ok(())
        }
        Err(error) if error.kind() == ErrorKind::NotFound => {
            println!("{{\"running\":false}}");
            Ok(())
        }
        Err(error) => Err(format!("Could not read the block: {error}")),
    }
}

fn privileged(command: &str, args: &[String]) -> Result<(), String> {
    if unsafe { geteuid() } != 0 {
        return Err("Focus needs an administrator to change the block. Approve the password prompt and try again.".into());
    }
    let _lock = Lock::acquire()?;
    match command {
        "start" => start(args),
        "extend" => extend(args),
        "clear" => clear(args.iter().any(|arg| arg == "--emergency")),
        "daemon" => daemon(),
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
    if let Some(ticket) = &request.approval {
        if !is_hex(&ticket.id, 32) || !is_hex(&ticket.commitment, 64) {
            return Err("The stop approval ticket is invalid.".into());
        }
    }
    if end <= now_secs() {
        return Err("Choose a block that ends in the future.".into());
    }
    let list = read_blocklist(Path::new(&blocklist_path))?;
    let built = plan(&list, &resolve_host)?;
    if let Some(previous) = read_session()? {
        if previous.end > now_secs() {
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
        approval: request.approval,
    };
    apply(&mut session, &built, true)?;
    write_session(&session)?;
    write_status(&session, true, &built.apps, false)?;
    if let Err(error) = install_daemon() {
        let _ = clear(true);
        return Err(error);
    }
    Ok(())
}

fn extend(args: &[String]) -> Result<(), String> {
    let request = read_request(args)?;
    let end = request.end.ok_or("Choose how many minutes to add.")?;
    let mut session = read_session()?.ok_or("There is no block to extend.")?;
    if session.end <= now_secs() {
        return Err("This block has ended. Start a new block.".into());
    }
    if end <= session.end {
        return Err("Extensions have to move the end later.".into());
    }
    session.end = end;
    write_session(&session)?;
    write_status(&session, true, &session.apps, false)?;
    Ok(())
}

fn daemon() -> Result<(), String> {
    let Some(mut session) = read_session()? else {
        return Ok(());
    };
    if session.end <= now_secs() {
        return clear(false);
    }
    if has_approved_stop(&session) {
        return clear_block(true, true);
    }
    let list = Blocklist {
        entries: session.entries.clone(),
        apps: session.apps.clone(),
        allowlist: session.allowlist,
        allow_local_networks: session.allow_local_networks,
        common_subdomains: session.common_subdomains,
    };
    let built = plan(&list, &resolve_host)?;
    // An app-only block has no system network files to maintain after starting.
    if !session.entries.is_empty() || session.allowlist {
        let previous_token = session.pf_token.clone();
        apply(&mut session, &built, false)?;
        if session.pf_token != previous_token {
            write_session(&session)?;
        }
    }
    write_status(&session, true, &built.apps, false)?;
    Ok(())
}

fn clear(emergency: bool) -> Result<(), String> {
    clear_block(emergency, false)
}

fn clear_block(emergency: bool, approved_stop: bool) -> Result<(), String> {
    let session = read_session()?;
    if let Some(session) = &session {
        if !emergency && session.end > now_secs() {
            return Err(format!(
                "This block stays on until it ends. Recovery, if the timer itself is wrong: sudo {} clear --emergency",
                LIBEXEC
            ));
        }
    }
    let hosts_saved = snapshot_hosts();
    let pf_saved = fs::read_to_string(PF_CONF).ok();
    let anchor_saved = fs::read_to_string(ANCHOR_FILE).ok();
    let hosts_result = write_host_files(&[]);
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
    if let Some(session) = &session {
        if let Some(token) = &session.pf_token {
            let _ = Command::new("/sbin/pfctl").args(["-X", token]).status();
        }
        write_status(session, false, &[], approved_stop)?;
        fs::remove_file(SESSION_PATH).map_err(|error| format!("Could not remove the finished block: {error}"))?;
    }
    let _ = fs::remove_file(DAEMON_PLIST);
    // When the daemon calls clear, bootout can terminate this process.
    let _ = Command::new("/bin/launchctl").args(["bootout", &format!("system/{DAEMON_LABEL}")]).status();
    Ok(())
}

fn apply(session: &mut Session, built: &Plan, initial: bool) -> Result<(), String> {
    let hosts_saved = snapshot_hosts();
    let pf_saved = fs::read_to_string(PF_CONF).map_err(|error| format!("Could not read {PF_CONF}: {error}"))?;
    let anchor_saved = fs::read_to_string(ANCHOR_FILE).unwrap_or_default();
    let previous_token = session.pf_token.clone();
    if let Err(error) = install_files(session, built, initial, &pf_saved) {
        restore_hosts(&hosts_saved);
        let _ = atomic_write(Path::new(PF_CONF), &pf_saved);
        let _ = atomic_write(Path::new(ANCHOR_FILE), &anchor_saved);
        if session.pf_token != previous_token {
            if let Some(token) = session.pf_token.take() {
                let _ = Command::new("/sbin/pfctl").args(["-X", &token]).status();
            }
        }
        return Err(error);
    }
    Ok(())
}

fn install_files(session: &mut Session, built: &Plan, initial: bool, original_pf: &str) -> Result<(), String> {
    let hosts_changed = write_host_files(&built.domains)?;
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
    let anchor_changed = fs::read_to_string(ANCHOR_FILE).ok().as_deref() != Some(built.rules.as_str());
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
        for address in built.kill_ips.iter().take(400) {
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

fn write_host_files(domains: &[String]) -> Result<bool, String> {
    let mut changed = false;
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
            changed = true;
        }
    }
    Ok(changed)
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

fn snapshot_hosts() -> Vec<(PathBuf, String)> {
    host_targets().into_iter().filter_map(|path| fs::read_to_string(&path).ok().map(|text| (path, text))).collect()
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
  <key>StartInterval</key><integer>20</integer>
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
    let text = serde_json::to_string_pretty(session).map_err(|error| error.to_string())?;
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

fn write_status(session: &Session, running: bool, apps: &[String], approved_stop: bool) -> Result<(), String> {
    let status = StatusFile {
        running,
        end: if running { Some(session.end) } else { None },
        apps: if running { apps.to_vec() } else { Vec::new() },
        error: None,
        approval_id: if running { session.approval.as_ref().map(|ticket| ticket.id.clone()) } else { None },
        approved_stop,
    };
    let path = PathBuf::from(&session.status_path);
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|error| format!("Could not create {}: {error}", parent.display()))?;
    }
    let text = serde_json::to_string(&status).map_err(|error| error.to_string())?;
    // Unchanged daemon refreshes should not churn the status file or wake the app.
    if read_user_file(&path, session.uid, text.len()).as_deref() == Some(text.as_str()) {
        return Ok(());
    }
    atomic_write(&path, &text)?;
    let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o644));
    let _ = chown(&path, Some(session.uid), Some(session.gid));
    Ok(())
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

fn resolve_host(host: &str) -> Vec<String> {
    let host = host.to_string();
    let (sender, receiver) = mpsc::channel();
    thread::spawn(move || {
        let found = (host.as_str(), 0u16)
            .to_socket_addrs()
            .map(|addresses| addresses.map(|address| address.ip().to_string()).collect::<Vec<_>>())
            .unwrap_or_default();
        let _ = sender.send(found);
    });
    match receiver.recv_timeout(Duration::from_secs(3)) {
        Ok(addresses) => {
            let mut unique = Vec::new();
            for address in addresses {
                if !unique.contains(&address) {
                    unique.push(address);
                }
            }
            unique
        }
        Err(_) => Vec::new(),
    }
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
        let file = fs::OpenOptions::new().create(true).read(true).write(true).open(&path).map_err(|error| format!("Could not lock the block: {error}"))?;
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
mod approval_tests {
    use super::*;

    #[test]
    fn an_approval_cannot_be_replayed_for_another_block() {
        let proof = "0".repeat(64);
        let mut ticket = ApprovalTicket {
            id: "1".repeat(32),
            commitment: format!("{:x}", Sha256::digest(proof.as_bytes())),
        };
        assert!(approval_matches(&ticket, &proof));
        assert!(!approval_matches(&ticket, &"1".repeat(64)));
        assert!(!approval_matches(&ticket, &(proof.clone() + "\n")));
        ticket.commitment = format!("{:x}", Sha256::digest("2".repeat(64)));
        assert!(!approval_matches(&ticket, &proof));
    }
}
