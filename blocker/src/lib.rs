//! Plans a Focus block. The website half follows the same hosts-file and packet-filter
//! shape as SelfControl: domain lines in `/etc/hosts`, and `block return` / `pass out`
//! rules for resolved addresses. The code is a new implementation. It does not copy
//! their daemon, and it never disables the system packet filter.

mod ranges;

use std::collections::{HashMap, HashSet};
use std::fmt::Write;
use std::hash::Hash;
use std::net::{Ipv4Addr, Ipv6Addr};

use serde::{Deserialize, Serialize};

pub const HOSTS_HEADER: &str = "# BEGIN FOCUS BLOCK";
pub const HOSTS_FOOTER: &str = "# END FOCUS BLOCK";
pub const PF_HEADER: &str = "# BEGIN FOCUS ANCHOR";
pub const PF_FOOTER: &str = "# END FOCUS ANCHOR";
pub const HOSTS_FILE: &str = "/etc/hosts";
pub const PF_CONF: &str = "/etc/pf.conf";
pub const ANCHOR_FILE: &str = "/etc/pf.anchors/local.focus";
pub const SESSION_PATH: &str = "/Library/Application Support/Focus/session.json";
pub const LIBEXEC: &str = "/usr/local/libexec/focus-block";
pub const DAEMON_PLIST: &str = "/Library/LaunchDaemons/local.focus.block.plist";
pub const DAEMON_LABEL: &str = "local.focus.block";

pub const VPN_HOST_FILES: &[&str] = &[
    "/etc/pulse-hosts.bak",
    "/etc/jnpr-pulse-hosts.bak",
    "/etc/pulse.hosts.bak",
    "/etc/jnpr-nc-hosts.bak",
    "/etc/hosts.ac",
];

pub const DEFAULT_HOSTS: &str = "\
##
# Host Database
#
# localhost is used to configure the loopback interface
# when the system is booting.  Do not change this entry.
##
127.0.0.1	localhost
255.255.255.255	broadcasthost
::1             localhost
fe80::1%lo0	localhost
";

const BRANDS: &[&str] = &[
    "google",
    "youtube",
    "picasa",
    "sketchup",
    "blogger",
    "blogspot",
];

const PROTECTED_APPS: &[&str] = &[
    "com.apple.loginwindow",
    "com.apple.windowserver",
    "com.apple.dock",
    "com.apple.systemuiserver",
    "com.apple.finder",
    "com.apple.spotlight",
    "com.apple.security.agent",
    "com.apple.authd",
    "local.controltrack.tracker",
    "local.focus.tracker",
];

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Entry {
    pub host: String,
    pub port: u16,
    pub mask: u8,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(default, rename_all = "camelCase")]
pub struct Blocklist {
    pub entries: Vec<String>,
    pub apps: Vec<String>,
    pub allowlist: bool,
    pub allow_local_networks: bool,
    pub common_subdomains: bool,
}

impl Default for Blocklist {
    fn default() -> Self {
        Self {
            entries: Vec::new(),
            apps: Vec::new(),
            allowlist: false,
            allow_local_networks: true,
            common_subdomains: true,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Plan {
    pub domains: Vec<String>,
    pub rules: String,
    pub kill_ips: Vec<String>,
    pub apps: Vec<String>,
    /// Keep the last usable answers per hostname. A failed refresh of one
    /// name must not drop its rules or stall updates for the other names.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    dns_answers: Option<HashMap<String, Vec<String>>>,
}

impl Plan {
    pub fn needs_dns(&self) -> bool {
        // Older plans lack the cache. Give those a chance to populate it.
        self.dns_answers.as_ref().is_none_or(|answers| !answers.is_empty())
    }
}

/// How often the daemon looks blocked hosts up again. Between lookups it reuses the stored plan.
pub const DNS_REFRESH_SECS: u64 = 600;
/// A full check of the system files even when no file event arrived.
pub const BACKSTOP_SECS: u64 = 300;
/// The wait after a failed daemon pass before it tries again.
pub const RETRY_SECS: u64 = 20;

/// A stored lookup is stale once the refresh interval has passed. A lookup time in the
/// future means the clock moved back, so it counts as stale too.
pub fn dns_due(now: u64, resolved_at: u64) -> bool {
    resolved_at == 0 || resolved_at > now || now - resolved_at >= DNS_REFRESH_SECS
}

/// A running block with the countdown held. `end` stays the committed end while paused.
/// Resume moves `end` later by the time spent paused. Nothing here can move it earlier.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BlockHold {
    pub end: u64,
    pub paused: bool,
    pub remaining: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HoldRequest {
    Pause,
    Resume,
}

impl BlockHold {
    /// Pause and resume are idempotent. Pausing a finished block fails so the daemon can end it.
    pub fn apply(self, request: HoldRequest, now: u64) -> Result<Self, &'static str> {
        match request {
            HoldRequest::Pause => {
                if self.paused {
                    return Ok(self);
                }
                if self.end <= now {
                    return Err("This block has ended.");
                }
                Ok(Self { end: self.end, paused: true, remaining: self.end - now })
            }
            HoldRequest::Resume => {
                if !self.paused {
                    return Ok(self);
                }
                Ok(Self { end: now.saturating_add(self.remaining), paused: false, remaining: 0 })
            }
        }
    }

    /// Adds time. While paused, the frozen remaining grows and the committed end stays put.
    pub fn extend(self, seconds: u64) -> Result<Self, &'static str> {
        if !(60..=14_400).contains(&seconds) {
            return Err("Enter between 1 and 240 minutes.");
        }
        if self.paused {
            return Ok(Self { remaining: self.remaining.saturating_add(seconds), ..self });
        }
        Ok(Self { end: self.end.saturating_add(seconds), ..self })
    }

    pub fn still_blocking(self, now: u64) -> bool {
        self.paused || self.end > now
    }
}

/// `pause` and `resume` only. Anything else is ignored so a crafted file cannot set the remaining time.
pub fn parse_hold_request(text: &str) -> Option<HoldRequest> {
    match text.trim() {
        "pause" => Some(HoldRequest::Pause),
        "resume" => Some(HoldRequest::Resume),
        _ => None,
    }
}

/// The next time the daemon has work: the block end, the backstop check, or a DNS refresh.
/// `resolved_at` is `None` when the block has nothing to look up.
pub fn next_wake(now: u64, end: u64, resolved_at: Option<u64>, last_verify: u64) -> u64 {
    let mut wake = end.min(last_verify.saturating_add(BACKSTOP_SECS));
    if let Some(resolved_at) = resolved_at {
        let refresh = if dns_due(now, resolved_at) { now } else { resolved_at + DNS_REFRESH_SECS };
        wake = wake.min(refresh);
    }
    wake.max(now)
}

/// Addresses that appeared in a refresh. Only these need their open connections reset.
pub fn new_kill_ips(old: &[String], new: &[String]) -> Vec<String> {
    // DNS answers are sorted per host. An unchanged refresh or a single
    // replacement doesn't need a hash table for the entire address list.
    let mut changed = new.iter().enumerate()
        .filter_map(|(i, address)| (old.get(i) != Some(address)).then_some(address));
    let Some(first) = changed.next() else { return Vec::new() };
    if changed.next().is_none() {
        return if old.contains(first) { Vec::new() } else { vec![first.clone()] };
    }
    let old: HashSet<_> = old.iter().collect();
    new.iter().filter(|address| !old.contains(*address)).cloned().collect()
}

pub fn load_blocklist_str(text: &str) -> Result<Blocklist, String> {
    let trimmed = text.trim();
    if trimmed.starts_with('{') {
        return serde_json::from_str(trimmed).map_err(|error| format!("The blocklist could not be read: {error}"));
    }
    let mut list = Blocklist::default();
    for line in trimmed.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some(value) = line.strip_prefix("allowlist ") {
            list.allowlist = value.trim() == "true";
            continue;
        }
        if let Some(app) = line.strip_prefix("app:") {
            let app = app.trim();
            if !app.is_empty() {
                list.apps.push(app.to_string());
            }
            continue;
        }
        list.entries.push(line.to_string());
    }
    Ok(list)
}

fn requested_apps<'a>(entries: &'a [String], apps: &'a [String]) -> impl Iterator<Item = &'a str> {
    let inline = entries.iter().filter_map(|raw| raw.trim().strip_prefix("app:"));
    inline.chain(apps.iter().map(String::as_str)).map(str::trim).filter(|app| !app.is_empty())
}

/// Legacy sessions need the same app list while their network plan is rebuilding.
pub fn blocked_apps(entries: &[String], apps: &[String]) -> Vec<String> {
    unique(requested_apps(entries, apps).filter(|app| !protected_app(app)).map(str::to_owned).collect())
}

pub fn plan(list: &Blocklist, resolver: &dyn Fn(&str) -> Vec<String>) -> Result<Plan, String> {
    plan_with_dns(list, None, |names| {
        names.into_iter().map(|host| {
            let answers = resolver(&host);
            (host, answers)
        }).collect()
    })
}

/// Request each distinct hostname once, then emit rules in blocklist order,
/// independent of the order in which the lookups finish.
pub fn plan_with_dns(
    list: &Blocklist,
    previous: Option<&Plan>,
    resolve: impl FnOnce(Vec<String>) -> HashMap<String, Vec<String>>,
) -> Result<Plan, String> {
    let mut entries = Vec::with_capacity(list.entries.len());
    for raw in &list.entries {
        if raw.trim().starts_with("app:") {
            continue;
        }
        if let Some(entry) = parse_entry(raw) {
            entries.push(entry);
        }
    }
    let apps = blocked_apps(&list.entries, &list.apps);
    if list.allowlist && entries.is_empty() {
        return Err("An allowlist needs at least one website. An empty allowlist would block the whole network.".into());
    }
    let expanded = expand_entries(&entries, list.common_subdomains);
    // Expansion already removes duplicate (host, port, mask) tuples. Only
    // lists with ports or masks can repeat a name in different tuples.
    let plain = expanded.iter().all(|e| e.mask == 0 && e.port == 0);
    let domains = if list.allowlist {
        Vec::new()
    } else {
        let names = expanded.iter()
            .filter(|e| e.port == 0 && e.host != "*" && !is_ip(&e.host) && !forbidden_host(&e.host))
            .map(|e| e.host.clone())
            .collect();
        if plain { names } else { unique(names) }
    };
    let mut seen = HashSet::new();
    let names: Vec<_> = expanded.iter().map(|e| &e.host)
        .filter(|host| uses_dns(host) && (plain || seen.insert(*host)))
        .cloned()
        .collect();
    let count = names.len();
    let mut answers = if count > 0 { resolve(names) } else { HashMap::new() };
    for addresses in answers.values_mut() {
        // DNS can rotate identical answers. A reorder must not cause a PF reload.
        addresses.retain(|ip| !forbidden_host(ip) && is_ip(ip));
        addresses.sort_unstable();
        addresses.dedup();
    }
    if answers.len() != count || answers.values().any(Vec::is_empty) {
        if let Some(previous) = previous {
            let Some(cache) = &previous.dns_answers else {
                // There is no safe way to recover per-host addresses from
                // older merged rules. Leave those rules intact.
                return Err("DNS was incomplete. Keeping the existing rules.".into());
            };
            for (host, ips) in cache {
                if answers.get(host).is_none_or(Vec::is_empty) {
                    answers.insert(host.clone(), ips.clone());
                }
            }
        }
        // An explicit allowlist or port entry needs a usable address. Extra
        // aliases such as www may not exist, and plain hosts work offline.
        for entry in &entries {
            if (list.allowlist || entry.port != 0) && uses_dns(&entry.host)
                && answers.get(&entry.host).is_none_or(Vec::is_empty)
            {
                return Err(format!("Could not resolve {} for its network rule.", entry.host));
            }
        }
        if answers.len() != count {
            // Include timed-out names in the cache so we still schedule a refresh.
            for entry in &expanded {
                if uses_dns(&entry.host) && !answers.contains_key(&entry.host) {
                    answers.insert(entry.host.clone(), Vec::new());
                }
            }
        }
    }
    let specs = pf_specs(&expanded, list.allowlist, &answers);
    let rules = render_rules(&specs, list.allowlist, list.allow_local_networks);
    if domains.is_empty() && rules.is_empty() && apps.is_empty() {
        if requested_apps(&list.entries, &list.apps).next().is_some() {
            return Err("That app has to keep running for the Mac to stay usable.".into());
        }
        return Err("Add at least one website or app.".into());
    }
    let any_ports = specs.iter().any(|spec| spec.port != 0);
    let kill_ips = specs.into_iter()
        .filter(|spec| spec.dest != "any" && spec.mask == 0)
        .map(|spec| spec.dest)
        .collect();
    Ok(Plan {
        domains,
        rules,
        kill_ips: if any_ports { unique(kill_ips) } else { kill_ips },
        apps,
        dns_answers: Some(answers),
    })
}

pub fn protected_app(id: &str) -> bool {
    let id = id.trim().trim_end_matches('/').to_ascii_lowercase();
    PROTECTED_APPS.iter().any(|item| *item == id)
        || id.ends_with("/focus-block")
        || id.ends_with("/focus")
}

pub fn parse_entry(raw: &str) -> Option<Entry> {
    let cleaned = clean_entry(raw)?;
    if !cleaned.contains(['/', ':']) {
        return accept(Entry { host: cleaned, port: 0, mask: 0 });
    }
    let entry = parse_bracket_ipv6(&cleaned).or_else(|| parse_simple(&cleaned))?;
    accept(entry)
}

fn clean_entry(raw: &str) -> Option<String> {
    // Only the authority may contain credentials. A profile path or query
    // can contain '@', and a numeric URL path is not a network mask.
    let text = raw.trim().split(['?', '#']).next()?;
    let url = text
        .split_once("://")
        .filter(|(scheme, _)| !scheme.contains('/'));
    let address = url.map_or(text, |(_, rest)| rest);
    let (authority, path) = address.split_once('/').unwrap_or((address, ""));
    let host = authority.rsplit('@').next()?;
    let mut text = host.to_ascii_lowercase();
    if url.is_none() && !path.is_empty() && is_ip(host.trim_matches(['[', ']'])) {
        let (bits, port) = path.split_once(':').unwrap_or((path, ""));
        if matches!(bits.parse::<u8>(), Ok(1..=128))
            && (port.is_empty() || port.parse::<u16>().is_ok())
        {
            text.push('/');
            text.push_str(path);
        }
    }
    text.retain(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_' | '/' | ':' | '[' | ']'));
    if text.is_empty() { None } else { Some(text) }
}

fn parse_simple(text: &str) -> Option<Entry> {
    let (host, mask, port) = if let Some(index) = text.find('/') {
        let (host, suffix) = text.split_at(index);
        let (mask, port) = mask_and_port(suffix)?;
        (host, mask, port)
    } else if text.parse::<Ipv6Addr>().is_ok() {
        (text, 0, 0)
    } else {
        let (host, port) = text.rsplit_once(':')?;
        (host, 0, leading_u16(port))
    };
    let host = if host.is_empty() { "*" } else { host };
    Some(Entry { host: host.to_owned(), port, mask })
}

fn parse_bracket_ipv6(text: &str) -> Option<Entry> {
    if !text.starts_with('[') {
        return None;
    }
    let end = text.find(']')?;
    let host = &text[1..end];
    host.parse::<Ipv6Addr>().ok()?;
    let (mask, port) = mask_and_port(&text[end + 1..])?;
    Some(Entry { host: host.to_string(), port, mask })
}

fn mask_and_port(rest: &str) -> Option<(u8, u16)> {
    if rest.is_empty() {
        return Some((0, 0));
    }
    if let Some(port_text) = rest.strip_prefix(':') {
        return Some((0, leading_u16(port_text)));
    }
    let suffix = rest.strip_prefix('/')?;
    let (mask, port) = suffix.split_once(':').unwrap_or((suffix, ""));
    Some((leading_u16(mask) as u8, leading_u16(port)))
}

fn leading_u16(text: &str) -> u16 {
    let end = text.bytes().take_while(u8::is_ascii_digit).count();
    text[..end].parse().unwrap_or(0)
}

fn accept(mut entry: Entry) -> Option<Entry> {
    // clean_entry keeps only ASCII.
    entry.host.truncate(253);
    if entry.host == "*" && entry.port == 0 {
        return None;
    }
    if forbidden_host(&entry.host) {
        return None;
    }
    Some(entry)
}

fn forbidden_host(host: &str) -> bool {
    matches!(host, "localhost" | "localhost.localdomain" | "broadcasthost" | "127.0.0.1" | "::1" | "0.0.0.0" | "::")
}

pub fn is_ip(host: &str) -> bool {
    host.parse::<Ipv4Addr>().is_ok() || host.parse::<Ipv6Addr>().is_ok()
}

fn uses_dns(host: &str) -> bool {
    host != "*" && !is_ip(host) && !is_google_family(host)
}

fn is_google_family(host: &str) -> bool {
    let mut labels = host.split('.').filter(|label| !label.is_empty());
    while let Some(label) = labels.next() {
        if BRANDS.contains(&label) {
            let mut count = 0;
            for suffix in labels {
                count += 1;
                if count > 2 || suffix.len() > 3 || !suffix.bytes().all(|c| c.is_ascii_alphabetic()) {
                    return false;
                }
            }
            return count > 0;
        }
        if !label.bytes().all(|c| c.is_ascii_alphanumeric()) {
            return false;
        }
    }
    false
}

fn expand_entries(entries: &[Entry], common: bool) -> Vec<Entry> {
    let mut out = Vec::with_capacity(entries.len() * if common { 2 } else { 1 });
    let mut facebook_ports = HashSet::new();
    for entry in entries {
        out.push(entry.clone());
        if !common || is_ip(&entry.host) || entry.host == "*" {
            continue;
        }
        if let Some(bare) = entry.host.strip_prefix("www.") {
            if !bare.is_empty() {
                out.push(entry.with_host(bare));
            }
        } else {
            out.push(Entry { host: format!("www.{}", entry.host), ..*entry });
        }
        if entry.belongs_to("twitter.com") {
            out.push(entry.with_host("api.twitter.com"));
        }
        if entry.belongs_to("netflix.com") {
            for host in ["assets.nflxext.com", "codex.nflxext.com", "nflxext.com"] {
                out.push(entry.with_host(host));
            }
        }
        if entry.belongs_to("facebook.com") && facebook_ports.insert(entry.port) {
            for cidr in ranges::FACEBOOK_V4 {
                if let Some(parsed) = parse_entry(cidr) {
                    out.push(Entry { port: entry.port, ..parsed });
                }
            }
        }
    }
    unique(out)
}

impl Entry {
    fn belongs_to(&self, domain: &str) -> bool {
        self.host.strip_suffix(domain).is_some_and(|prefix| prefix.is_empty() || prefix.ends_with('.'))
    }

    fn with_host(&self, host: &str) -> Entry {
        Entry { host: host.to_string(), port: self.port, mask: self.mask }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct Spec {
    dest: String,
    port: u16,
    mask: u8,
}

fn pf_specs(entries: &[Entry], allowlist: bool, answers: &HashMap<String, Vec<String>>) -> Vec<Spec> {
    let mut specs = Vec::with_capacity(entries.len());
    let mut google_ports = HashSet::new();
    for entry in entries {
        if entry.host == "*" {
            specs.push(Spec { dest: "any".into(), port: entry.port, mask: 0 });
            continue;
        }
        if let Some(addresses) = answers.get(&entry.host) {
            for address in addresses {
                let mask = mask_for(address, entry.mask);
                specs.push(Spec { dest: address.clone(), port: entry.port, mask });
            }
            continue;
        }
        if is_ip(&entry.host) {
            let mask = mask_for(&entry.host, entry.mask);
            specs.push(Spec { dest: entry.host.clone(), port: entry.port, mask });
            continue;
        }
        if allowlist && is_google_family(&entry.host) && google_ports.insert(entry.port) {
            for range in ranges::GOOGLE_RANGES {
                if let Some(parsed) = parse_entry(range) {
                    specs.push(Spec { dest: parsed.host, port: entry.port, mask: parsed.mask });
                }
            }
        }
    }
    unique(specs)
}

fn mask_for(host: &str, mask: u8) -> u8 {
    if mask > 32 && host.parse::<Ipv4Addr>().is_ok() { 0 } else { mask }
}

fn render_rules(specs: &[Spec], allowlist: bool, allow_local: bool) -> String {
    if specs.is_empty() && !allowlist {
        return String::new();
    }
    let mut rules = String::with_capacity(32 + specs.len() * 112);
    rules.push_str("# Focus packet filter anchor\n");
    if allowlist {
        rules.push_str("block return out proto tcp from any to any\n");
        rules.push_str("block return out proto udp from any to any\n");
        if allow_local {
            for network in ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "fc00::/7", "fe80::/10"] {
                for proto in ["tcp", "udp"] {
                    writeln!(rules, "pass out proto {proto} from any to {network}").unwrap();
                }
            }
        }
    }
    let verb = if allowlist { "pass" } else { "block return" };
    for spec in specs {
        for proto in ["tcp", "udp"] {
            write!(rules, "{verb} out proto {proto} from any to {}", spec.dest).unwrap();
            if spec.mask != 0 {
                write!(rules, "/{}", spec.mask).unwrap();
            }
            if spec.port > 0 {
                write!(rules, " port {}", spec.port).unwrap();
            }
            rules.push('\n');
        }
    }
    if allowlist {
        for (proto, port) in [("tcp", 53), ("udp", 53), ("udp", 123), ("tcp", 67), ("udp", 67), ("tcp", 68), ("udp", 68), ("udp", 5353), ("tcp", 5353)] {
            writeln!(rules, "pass out proto {proto} from any to any port {port}").unwrap();
        }
    }
    rules
}

pub fn render_hosts(original: &str, domains: &[String]) -> String {
    let mut base = strip_block(original, HOSTS_HEADER, HOSTS_FOOTER);
    if !base.ends_with('\n') && !base.is_empty() {
        base.push('\n');
    }
    if domains.is_empty() {
        return base;
    }
    writeln!(base, "\n{HOSTS_HEADER}").unwrap();
    for domain in domains {
        writeln!(base, "0.0.0.0\t{domain}\n::\t{domain}").unwrap();
    }
    writeln!(base, "{HOSTS_FOOTER}").unwrap();
    base
}

pub fn hosts_block_present(text: &str) -> bool {
    text.lines().any(|line| line == HOSTS_HEADER)
}

fn split_marker<'a>(text: &'a str, marker: &str) -> Option<(&'a str, &'a str)> {
    let mut offset = 0;
    for line in text.split_inclusive('\n') {
        if line.trim_end_matches(['\r', '\n']) == marker {
            return Some((&text[..offset], &text[offset + line.len()..]));
        }
        offset += line.len();
    }
    None
}

fn strip_block(original: &str, header: &str, footer: &str) -> String {
    let Some((prefix, body)) = split_marker(original, header) else {
        return original.to_string();
    };
    // Remove our blank separator, never the previous line's own newline.
    let prefix = if prefix == "\n" || prefix.ends_with("\n\n") {
        &prefix[..prefix.len() - 1]
    } else if prefix == "\r\n" || prefix.ends_with("\n\r\n") {
        &prefix[..prefix.len() - 2]
    } else {
        prefix
    };
    let suffix = if let Some((_, rest)) = split_marker(body, footer) {
        rest
    } else {
        // A truncated stanza ends at the first line we didn't generate.
        let mut rest = body;
        for line in body.split_inclusive('\n') {
            let text = line.trim_end_matches(['\r', '\n']);
            let belongs = if header == HOSTS_HEADER {
                text.starts_with("0.0.0.0\t") || text.starts_with("::\t")
            } else {
                text == PF_ANCHOR || text == pf_load_anchor()
            };
            if !belongs {
                break;
            }
            rest = &rest[line.len()..];
        }
        rest
    };
    [prefix, suffix].concat()
}

const PF_ANCHOR: &str = "anchor \"local.focus\"";

fn pf_load_anchor() -> String {
    format!("load {PF_ANCHOR} from \"{ANCHOR_FILE}\"")
}

pub fn splice_pf_conf(original: &str, enable: bool) -> Result<String, String> {
    if original.trim().is_empty() {
        return Err("pf.conf is empty, so Focus left it unchanged.".into());
    }
    let mut base = strip_block(original, PF_HEADER, PF_FOOTER);
    if !base.ends_with('\n') {
        base.push('\n');
    }
    if !enable {
        return Ok(base);
    }
    writeln!(base, "\n{PF_HEADER}\n{PF_ANCHOR}").unwrap();
    writeln!(base, "{}\n{PF_FOOTER}", pf_load_anchor()).unwrap();
    Ok(base)
}

pub fn pf_anchor_present(text: &str) -> bool {
    text.lines().any(|line| line == PF_HEADER)
}

/// Preserve the first occurrence and rule order. Borrow the keys for the first
/// pass so a large list needs no second copy of its host names and addresses.
fn unique<T: Eq + Hash>(mut values: Vec<T>) -> Vec<T> {
    if values.len() < 2 {
        return values;
    }
    let mut seen = HashSet::with_capacity(values.len());
    let keep: Vec<_> = values.iter().map(|v| seen.insert(v)).collect();
    if seen.len() != values.len() {
        let mut keep = keep.into_iter();
        values.retain(|_| keep.next().unwrap());
    }
    values
}

pub fn run_self_test() -> Result<(), String> {
    let entry = |raw: &str| parse_entry(raw).ok_or_else(|| format!("could not parse {raw}"));
    let site = entry("http://mysite.com/a/b#cool")?;
    check(site.host == "mysite.com" && site.port == 0, "path and scheme")?;
    let port = entry("www.selfcontrolapp.com:73")?;
    check(port.host == "www.selfcontrolapp.com" && port.port == 73, "named port")?;
    let cnn = entry("cnn.com:54")?;
    check(cnn.host == "cnn.com" && cnn.port == 54, "cnn port")?;
    check(parse_entry("127.0.0.1/20").is_none(), "loopback is refused")?;
    let lan = entry("192.168.1.1/24")?;
    check(lan.host == "192.168.1.1" && lan.mask == 24 && lan.port == 0, "cidr")?;
    let both = entry("1.2.3.4/24:80")?;
    check(both.host == "1.2.3.4" && both.mask == 24 && both.port == 80, "mask and port")?;
    let star = entry(":80")?;
    check(star.host == "*" && star.port == 80, "star port")?;
    check(parse_entry("*").is_none() && parse_entry("   ").is_none(), "bare star")?;
    let v6 = entry("2001:db8::10")?;
    check(v6.host == "2001:db8::10" && v6.port == 0, "ipv6")?;

    let block = plan(&Blocklist { entries: vec!["reddit.com".into(), "youtube.com".into()], ..Blocklist::default() }, &|host| {
        vec![format!("203.0.113.{}", host.len().min(200))]
    })?;
    check(block.domains.iter().any(|domain| domain == "reddit.com"), "reddit hosts")?;
    check(block.domains.iter().any(|domain| domain == "www.reddit.com"), "www reddit")?;
    check(block.domains.iter().any(|domain| domain == "youtube.com"), "youtube hosts")?;
    check(!block.rules.contains("to 203.0.113.11\n") && !block.rules.contains("to 203.0.113.15\n"), "google family stays out of pf in block mode")?;
    check(block.rules.contains("block return out proto tcp from any to 203.0.113.10\n"), "resolved block rule")?;
    check(block.rules.contains("block return out proto udp from any to 203.0.113."), "udp block rule")?;

    let twitter = plan(&Blocklist { entries: vec!["twitter.com".into()], common_subdomains: true, ..Blocklist::default() }, &|_| vec!["198.51.100.8".into()])?;
    check(twitter.domains.iter().any(|domain| domain == "api.twitter.com"), "twitter api")?;
    let facebook = plan(&Blocklist { entries: vec!["facebook.com".into()], ..Blocklist::default() }, &|_| vec!["198.51.100.9".into()])?;
    check(facebook.rules.contains("to 157.240.0.0/16"), "facebook ranges")?;
    let netflix = plan(&Blocklist { entries: vec!["netflix.com".into()], ..Blocklist::default() }, &|_| Vec::new())?;
    check(netflix.domains.iter().any(|domain| domain == "nflxext.com"), "netflix cdn")?;

    let allow = plan(&Blocklist { entries: vec!["example.com".into()], allowlist: true, allow_local_networks: true, ..Blocklist::default() }, &|_| vec!["203.0.113.10".into()])?;
    check(allow.domains.is_empty(), "allowlist skips hosts file")?;
    check(allow.rules.contains("block return out proto tcp from any to any\n"), "allowlist default block")?;
    check(allow.rules.contains("pass out proto tcp from any to 203.0.113.10\n"), "allowlist pass")?;
    check(allow.rules.contains("pass out proto udp from any to any port 53\n"), "dns pass")?;
    check(allow.rules.contains("pass out proto udp from any to any port 123\n"), "ntp pass")?;
    check(allow.rules.contains("pass out proto udp from any to 10.0.0.0/8\n"), "local pass")?;
    check(plan(&Blocklist { allowlist: true, entries: vec![], ..Blocklist::default() }, &|_| Vec::new()).is_err(), "empty allowlist refused")?;

    let hosts = "127.0.0.1\tlocalhost\n";
    let with_block = render_hosts(hosts, &["reddit.com".into()]);
    check(with_block.contains("0.0.0.0\treddit.com\n::\treddit.com\n"), "hosts lines")?;
    check(with_block.contains(HOSTS_HEADER) && with_block.contains(HOSTS_FOOTER), "hosts markers")?;
    check(render_hosts(&with_block, &[]) == hosts, "hosts removal restores the original")?;
    let broken = format!("{hosts}{HOSTS_HEADER}\n0.0.0.0\told.test\n# user note\n");
    let repaired = render_hosts(&broken, &[]);
    check(repaired.contains("# user note"), "a missing footer does not eat later lines")?;

    let conf = "set skip on lo0\nanchor \"com.apple/*\"\n";
    let enabled = splice_pf_conf(conf, true)?;
    check(enabled.contains("anchor \"local.focus\"\n"), "anchor line")?;
    check(splice_pf_conf(&enabled, false)? == conf, "anchor removal")?;
    check(splice_pf_conf("\n", true).is_err(), "empty pf.conf is refused")?;
    check(protected_app("com.apple.finder") && !protected_app("com.example.Demo"), "protected apps")?;
    let apps_only = plan(&Blocklist { apps: vec!["com.example.Demo".into()], entries: vec![], common_subdomains: false, ..Blocklist::default() }, &|_| Vec::new())?;
    check(apps_only.rules.is_empty() && apps_only.apps == vec!["com.example.Demo".to_string()], "app only block")?;
    Ok(())
}

fn check(condition: bool, message: &str) -> Result<(), String> {
    if condition { Ok(()) } else { Err(format!("self-test failed: {message}")) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_test() {
        run_self_test().unwrap();
    }

    #[test]
    fn partial_blocklists_keep_defaults_and_explicit_overrides() {
        assert_eq!(load_blocklist_str("  \n").unwrap(), Blocklist::default());
        let partial = load_blocklist_str(r#"{"entries":["site.test"]}"#).unwrap();
        assert!(partial.common_subdomains && partial.allow_local_networks);
        let custom = load_blocklist_str(r#"{"commonSubdomains":false,"allowLocalNetworks":false}"#).unwrap();
        assert!(!custom.common_subdomains && !custom.allow_local_networks);
    }

    #[test]
    fn related_network_rules_require_an_exact_domain_or_subdomain() {
        for (prefix, related) in [("", true), ("media.", true), ("not", false)] {
            for allowlist in [false, true] {
                let entries = ["twitter.com", "netflix.com", "facebook.com"].map(|site| format!("{prefix}{site}"));
                let list = Blocklist { entries: entries.to_vec(), allowlist, ..Blocklist::default() };
                let built = plan(&list, &|host| {
                    let address = match host {
                        "api.twitter.com" => "203.0.113.2",
                        "nflxext.com" => "203.0.113.3",
                        _ => "203.0.113.1",
                    };
                    vec![address.into()]
                }).unwrap();
                for rule in ["203.0.113.2", "203.0.113.3", "157.240.0.0/16"] {
                    assert_eq!(built.rules.contains(rule), related, "prefix={prefix:?} allowlist={allowlist} {rule}");
                }
            }
        }
    }

    #[test]
    fn resolves_a_host_once_per_plan_across_ports() {
        let list = Blocklist {
            entries: (8000..8010).map(|port| format!("example.com:{port}")).collect(),
            common_subdomains: false,
            ..Blocklist::default()
        };
        let calls = std::cell::Cell::new(0);
        let built = plan(&list, &|_| {
            calls.set(calls.get() + 1);
            vec!["203.0.113.10".into()]
        }).unwrap();
        assert_eq!(calls.get(), 1);
        let ports: Vec<_> = built.rules.lines().filter(|line| line.contains("proto tcp"))
            .map(|line| line.split_whitespace().last().unwrap().parse::<u16>().unwrap()).collect();
        assert_eq!(ports, (8000..8010).collect::<Vec<_>>());
    }

    #[test]
    fn static_rules_skip_dns_and_old_plans_allow_a_refresh() {
        let list = Blocklist {
            entries: vec!["youtube.com".into(), "192.0.2.10".into(), ":443".into()],
            ..Blocklist::default()
        };
        let built = plan_with_dns(&list, None, |_| panic!("no lookups expected")).unwrap();
        assert!(!built.needs_dns());
        let mut old = serde_json::to_value(&built).unwrap();
        old.as_object_mut().unwrap().remove("dnsAnswers");
        assert!(serde_json::from_value::<Plan>(old).unwrap().needs_dns());
    }

    #[test]
    fn batch_answers_preserve_order_and_deduplicate_rules_and_apps() {
        let list = Blocklist {
            entries: ["one.test", "two.test", "one.test", "three.test", "one.test:443"]
                .map(String::from).to_vec(),
            apps: ["app.b", "app.a", "app.b"].map(String::from).to_vec(),
            common_subdomains: false,
            ..Blocklist::default()
        };
        let built = plan_with_dns(&list, None, |names| {
            assert_eq!(names, ["one.test", "two.test", "three.test"]);
            HashMap::from([
                ("three.test".into(), vec!["203.0.113.8".into()]),
                ("two.test".into(), vec!["203.0.113.3".into(), "127.0.0.1".into()]),
                ("one.test".into(), vec!["203.0.113.8".into(), "invalid".into()]),
            ])
        }).unwrap();
        assert!(built.needs_dns());
        assert_eq!(built.domains, ["one.test", "two.test", "three.test"]);
        assert_eq!(built.apps, ["app.b", "app.a"]);
        assert_eq!(built.kill_ips, ["203.0.113.8", "203.0.113.3"]);
        assert_eq!(built.rules.matches("proto tcp").count(), 3);
        assert!(built.rules.contains("to 203.0.113.8 port 443"));
        assert!(!built.rules.contains("127.0.0.1"));
    }

    #[test]
    fn a_partial_refresh_keeps_known_good_rules_per_host() {
        let list = Blocklist {
            entries: ["still.test", "changed.test", "missing.test", "offline.test"].map(String::from).to_vec(),
            common_subdomains: false,
            ..Blocklist::default()
        };
        let original = plan(&list, &|host| {
            let n = list.entries.iter().position(|e| e == host).unwrap() + 1;
            vec![format!("203.0.113.{n}")]
        }).unwrap();
        let partial = |_: Vec<String>| HashMap::from([
            ("still.test".into(), vec!["0.0.0.0".into(), "::".into()]),
            ("changed.test".into(), vec!["203.0.113.9".into()]),
            ("offline.test".into(), vec![]),
        ]);
        let updated = plan_with_dns(&list, Some(&original), partial).unwrap();
        assert_eq!(updated.kill_ips, ["203.0.113.1", "203.0.113.9", "203.0.113.3", "203.0.113.4"]);
        assert_eq!(plan_with_dns(&list, Some(&updated), |_| HashMap::new()).unwrap(), updated);
        let legacy = Plan { dns_answers: None, ..original };
        assert!(plan_with_dns(&list, Some(&legacy), partial).is_err());
    }

    #[test]
    fn timed_out_initial_dns_keeps_hosts_but_never_installs_a_partial_allowlist() {
        let mut list = Blocklist { entries: vec!["example.test".into()], ..Blocklist::default() };
        let offline = plan_with_dns(&list, None, |_| HashMap::new()).unwrap();
        assert!(offline.needs_dns());
        assert_eq!(offline.domains, ["example.test", "www.example.test"]);
        list.allowlist = true;
        assert!(plan_with_dns(&list, None, |_| HashMap::new()).is_err());
    }

    #[test]
    fn explicit_dns_rules_require_usable_answers_even_if_a_plain_host_came_first() {
        let mut list = Blocklist { entries: vec!["example.test".into()], allowlist: true, ..Blocklist::default() };
        assert!(plan(&list, &|_| vec![]).is_err());
        assert!(plan(&list, &|_| vec!["0.0.0.0".into(), "::".into()]).is_err());
        let active = plan(&list, &|host| {
            if host == "example.test" { vec!["203.0.113.8".into()] } else { vec![] }
        }).unwrap();
        assert_eq!(plan_with_dns(&list, Some(&active), |_| HashMap::new()).unwrap(), active);
        list.allowlist = false;
        list.entries.push("example.test:443".into());
        assert!(plan_with_dns(&list, None, |_| HashMap::new()).is_err());
        assert!(plan(&list, &|_| vec![]).is_err());
    }

    #[test]
    fn reordered_dns_answers_produce_the_same_plan() {
        let list = Blocklist { entries: vec!["example.com".into()], ..Blocklist::default() };
        let first = plan(&list, &|_| vec!["203.0.113.10".into(), "203.0.113.20".into()]).unwrap();
        let second = plan(&list, &|_| vec!["203.0.113.20".into(), "203.0.113.10".into(), "203.0.113.10".into()]).unwrap();
        assert_eq!(first, second);
    }

    #[test]
    fn dns_refresh_timing() {
        assert!(dns_due(1_000, 0));
        assert!(!dns_due(1_000, 1_000 - DNS_REFRESH_SECS + 1));
        assert!(dns_due(1_000, 1_000 - DNS_REFRESH_SECS));
        assert!(dns_due(1_000, 2_000), "a lookup in the future means the clock moved back");
    }

    #[test]
    fn pause_freezes_the_countdown_and_resume_gives_that_time_back() {
        let start = BlockHold { end: 1_000, paused: false, remaining: 0 };
        let paused = start.apply(HoldRequest::Pause, 700).unwrap();
        assert_eq!(paused, BlockHold { end: 1_000, paused: true, remaining: 300 });
        assert!(paused.still_blocking(5_000));
        assert_eq!(paused.apply(HoldRequest::Pause, 800).unwrap(), paused);
        let resumed = paused.apply(HoldRequest::Resume, 5_000).unwrap();
        assert_eq!(resumed, BlockHold { end: 5_300, paused: false, remaining: 0 });
        assert_eq!(parse_hold_request(" pause\n"), Some(HoldRequest::Pause));
        assert_eq!(parse_hold_request("resume"), Some(HoldRequest::Resume));
        assert_eq!(parse_hold_request("resume 1"), None);
        assert!(start.apply(HoldRequest::Pause, 1_000).is_err());
        let longer = paused.extend(15 * 60).unwrap();
        assert_eq!(longer.remaining, 300 + 15 * 60);
        assert_eq!(longer.end, paused.end);
        assert!(paused.extend(30).is_err());
    }

    #[test]
    fn next_wake_picks_the_earliest_job() {
        let now = 10_000;
        // Backstop first.
        assert_eq!(next_wake(now, now + 3_600, Some(now), now), now + BACKSTOP_SECS);
        // DNS refresh first when the backstop just ran.
        assert_eq!(next_wake(now, now + 3_600, Some(now - DNS_REFRESH_SECS + 30), now), now + 30);
        // Block end first.
        assert_eq!(next_wake(now, now + 12, Some(now), now), now + 12);
        // Nothing to resolve.
        assert_eq!(next_wake(now, now + 3_600, None, now), now + BACKSTOP_SECS);
        // Overdue work never schedules into the past.
        assert_eq!(next_wake(now, now - 5, Some(now), now), now);
        assert_eq!(next_wake(now, now + 3_600, Some(now + 50), now), now);
        assert_eq!(next_wake(now, now + 3_600, None, 0), now);
    }

    #[test]
    fn only_new_addresses_are_reset() {
        let old = vec!["203.0.113.1".to_string(), "203.0.113.2".to_string()];
        let new = vec!["203.0.113.2".to_string(), "203.0.113.3".to_string()];
        assert_eq!(new_kill_ips(&old, &new), vec!["203.0.113.3".to_string()]);
        assert!(new_kill_ips(&new, &new).is_empty());
        let replaced = vec![old[0].clone(), new[1].clone()];
        assert_eq!(new_kill_ips(&old, &replaced), [new[1].clone()]);
        assert!(new_kill_ips(&old, &old[..1]).is_empty());
        assert!(new_kill_ips(&old, &old[1..]).is_empty());
        assert_eq!(new_kill_ips(&old[..1], &old), [old[1].clone()]);
        assert!(new_kill_ips(&old, &[old[1].clone(), old[0].clone()]).is_empty());
    }

    #[test]
    fn addresses_and_ports_survive_url_cleanup() {
        for (input, host, mask, port) in [
            (
                " HTTPS://user@Example.COM:8443/watch?v=1 ",
                "example.com",
                0,
                8443,
            ),
            (
                "https://example.test/@profile?email=a@b.test",
                "example.test",
                0,
                0,
            ),
            ("https://example.test/24", "example.test", 0, 0),
            ("example.test/1", "example.test", 0, 0),
            ("example.test:8443/24", "example.test", 0, 8443),
            ("user@example.test/1", "example.test", 0, 0),
            ("https://192.0.2.0/24", "192.0.2.0", 0, 0),
            ("example.test/@person", "example.test", 0, 0),
            (
                "example.test?redirect=https://other.test/",
                "example.test",
                0,
                0,
            ),
            ("example.com/stream", "example.com", 0, 0),
            ("192.0.2.0/24:443", "192.0.2.0", 24, 443),
            ("[2001:db8::1]/64:80", "2001:db8::1", 64, 80),
            ("2001:db8::1/64", "2001:db8::1", 64, 0),
            (":443", "*", 0, 443),
        ] {
            assert_eq!(parse_entry(input), Some(Entry { host: host.into(), port, mask }), "{input}");
        }
    }

    #[test]
    fn removing_a_block_preserves_adjacent_lines_and_loopback_entries() {
        let hosts = format!("127.0.0.1\tlocalhost\n{HOSTS_HEADER}\n0.0.0.0\texample.test\n::\texample.test\n::1\tlocalhost\n# note\n");
        assert_eq!(
            render_hosts(&hosts, &[]),
            "127.0.0.1\tlocalhost\n::1\tlocalhost\n# note\n"
        );
        let pf =
            format!("set skip on lo0\n{PF_HEADER}\nanchor \"local.focus\"\n{PF_FOOTER}\n# note\n");
        assert_eq!(
            splice_pf_conf(&pf, false).unwrap(),
            "set skip on lo0\n# note\n"
        );
        let enabled = splice_pf_conf(&pf, true).unwrap();
        assert_eq!(splice_pf_conf(&enabled, true).unwrap(), enabled);
    }

    #[test]
    fn only_exact_marker_lines_belong_to_focus() {
        let hosts = "# BEGIN FOCUS BLOCKLIST CONFIGURATION\n0.0.0.0\tmy-site.example\n# END FOCUS BLOCKLIST CONFIGURATION\n";
        assert!(!hosts_block_present(hosts));
        assert_eq!(render_hosts(hosts, &[]), hosts);
        let pf = "# BEGIN FOCUS ANCHORS\nanchor \"example\"\n# END FOCUS ANCHORS\n";
        assert!(!pf_anchor_present(pf));
        assert_eq!(splice_pf_conf(pf, false).unwrap(), pf);
        let crlf = render_hosts("::1\tlocalhost\n", &["example.test".into()]).replace('\n', "\r\n");
        assert!(hosts_block_present(&crlf));
        assert_eq!(render_hosts(&crlf, &[]), "::1\tlocalhost\r\n");
    }

    #[test]
    fn truncated_anchor_does_not_consume_an_unrelated_rule() {
        let original = "set skip on lo0\n";
        let enabled = splice_pf_conf(original, true).unwrap();
        let broken = enabled.replace(PF_FOOTER, "anchor \"user-rule\"");
        assert_eq!(
            splice_pf_conf(&broken, false).unwrap(),
            "set skip on lo0\nanchor \"user-rule\"\n"
        );
    }

    #[test]
    fn plan_round_trips_through_json() {
        let list = Blocklist { entries: vec!["example.com".into()], ..Blocklist::default() };
        let built = plan(&list, &|_| vec!["203.0.113.10".into()]).unwrap();
        let text = serde_json::to_string(&built).unwrap();
        assert_eq!(serde_json::from_str::<Plan>(&text).unwrap(), built);
    }
}
