// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// The helper: checks every request against its own policy, applies it,
// records it. Antodon's node is not trusted to have checked anything.
//
// Checks for block_ip (spec FR-RE-06, §13): a valid unicast address; not
// loopback, not one of this host's addresses, not in never_block, not the
// source of a live SSH, login or VPN session; a ttl between 1 s and max_ttl_s;
// at most max_blocks_per_minute new blocks a minute and max_active_blocks
// at once. Every request and its outcome goes to stderr as a JSON line
// (journald keeps it as antodon-helper) and back to the caller.

use crate::config::Config;
use crate::firewall::{self, Backend};
use crate::net::{normalise, own_addresses, Cidr};
use crate::knock;
use crate::protocol::{self, Action, AllowSsh, BlockIp, Direction, Failure, Request, UnblockIp};
use crate::state::{Block, State};
use serde_json::{json, Value};
use std::collections::{HashSet, VecDeque};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::IpAddr;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::io::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_LINE: u64 = 64 * 1024;
const MAX_CONNECTIONS: usize = 16;

pub type PeersFn = Box<dyn Fn() -> HashSet<IpAddr> + Send + Sync>;

pub struct Helper {
    pub cfg: Config,
    backend: Box<dyn Backend>,
    never: Vec<Cidr>,
    layout: firewall::Layout,
    /// knocks the kernel copied to the helper, for the node (knock.rs)
    pub knocks: Arc<knock::Queue>,
    peers: PeersFn,
    inner: Mutex<Inner>,
}

struct Inner {
    state: State,
    recent: VecDeque<u64>,
    ensured: bool,
    /// addresses a knock let reach SSH: (ip, peer, until); and when, for the rate
    allows: Vec<(IpAddr, String, u64)>,
    recent_allows: VecDeque<u64>,
}

const MAX_ALLOWS_PER_MINUTE: usize = 30;

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

impl Helper {
    pub fn new(cfg: Config, backend: Box<dyn Backend>, peers: PeersFn) -> Result<Helper, String> {
        let never = cfg.never_block.iter().map(|s| Cidr::parse(s)).collect::<Result<Vec<_>, _>>()?;
        let mut state = State::load(&cfg.state_file);
        state.prune(now());
        let layout = firewall::Layout {
            knock: cfg.knock_port.map(|p| (p, cfg.knock_nflog_group)),
            gate: cfg.ssh_gate.then(|| firewall::Gate { ssh_ports: cfg.ssh_ports.clone(), never: never.clone() }),
        };
        Ok(Helper { cfg, backend, never, layout, peers, knocks: Arc::new(knock::Queue::default()),
                    inner: Mutex::new(Inner { state, recent: VecDeque::new(), ensured: false,
                                              allows: vec![], recent_allows: VecDeque::new() }) })
    }

    /// One request line → one response, recorded.
    pub fn handle_line(&self, line: &str, peer_uid: u32) -> Value {
        let (id, action_name, params, outcome) = match serde_json::from_str::<Request>(line) {
            Ok(req) => {
                let out = protocol::action(&req).and_then(|a| self.handle(a));
                (req.id.clone(), req.action.clone(), req.params.clone(), out)
            }
            Err(e) => (Value::Null, String::new(), Value::Null, Err(Failure::new("bad_request", e.to_string()))),
        };
        let response = match &outcome {
            Ok(result) => protocol::ok(&id, result.clone()),
            Err(f) => protocol::error(&id, f),
        };
        eprintln!("{}", json!({"time": now(), "peer_uid": peer_uid, "id": id, "action": action_name, "params": params,
                               "ok": outcome.is_ok(), "error": outcome.as_ref().err().map(|f| f.code)}));
        response
    }

    pub fn handle(&self, action: Action) -> Result<Value, Failure> {
        match action {
            Action::Ping => Ok(json!({"pong": true, "version": env!("CARGO_PKG_VERSION")})),
            Action::FirewallState => Ok(self.firewall_state()),
            Action::BlockIp(b) => self.block(b),
            Action::UnblockIp(u) => self.unblock(u),
            Action::NetSnapshot => Ok(crate::inspect::net_snapshot()),
            Action::DockerSnapshot => Ok(crate::inspect::docker_snapshot()),
            Action::KnockTake(k) => match self.cfg.knock_port {
                Some(_) => Ok(json!({"knocks": knock::to_json(&self.knocks.take(k.wait_ms))})),
                None => Err(Failure::new("not_configured", "port knocking is off (knock_port in helper.toml)")),
            },
            Action::AllowSsh(a) => self.allow_ssh(a),
            Action::FileStates => Ok(crate::files::file_states()),
        }
    }

    fn firewall_state(&self) -> Value {
        let t = now();
        let mut inner = self.inner.lock().unwrap();
        inner.state.prune(t);
        inner.allows.retain(|a| a.2 > t);
        let allows: Vec<Value> = inner.allows.iter().map(|(ip, p, until)| json!({"ip": ip.to_string(), "peer": p, "expires_at": until})).collect();
        json!({"table_present": self.backend.table_present(), "blocks": inner.state.blocks,
               "max_active_blocks": self.cfg.max_active_blocks,
               "knock": {"port": self.cfg.knock_port, "ssh_gate": self.cfg.ssh_gate, "ssh_ports": self.cfg.ssh_ports,
                         "max_ttl_s": self.cfg.knock_max_ttl_s, "allowed": allows}})
    }

    /// The node verified a peer's knock: ip reaches SSH for ttl_s.
    fn allow_ssh(&self, a: AllowSsh) -> Result<Value, Failure> {
        if self.cfg.knock_port.is_none() {
            return Err(Failure::new("not_configured", "port knocking is off (knock_port in helper.toml)"));
        }
        let ip = parse_ip(&a.ip)?;
        if a.ttl_s == 0 || a.ttl_s > self.cfg.knock_max_ttl_s {
            return Err(Failure::new("bad_request", format!("ttl_s must be 1 to {}", self.cfg.knock_max_ttl_s)));
        }
        let t = now();
        let mut inner = self.inner.lock().unwrap();
        inner.state.prune(t);
        if inner.state.contains(&ip.to_string(), "in") {
            return Err(Failure::new("blocked", format!("{} is blocked: a knock does not lift a block", ip)));
        }
        while inner.recent_allows.front().is_some_and(|x| *x + 60 <= t) {
            inner.recent_allows.pop_front();
        }
        if inner.recent_allows.len() >= MAX_ALLOWS_PER_MINUTE {
            return Err(Failure::new("limit", format!("more than {} SSH openings a minute", MAX_ALLOWS_PER_MINUTE)));
        }
        if !inner.ensured {
            self.backend.apply(firewall::ensure_commands(&self.layout)).map_err(|e| Failure::new("firewall_failed", e))?;
            inner.ensured = true;
        }
        // an address opened already gets its new timeout: delete (ignored if gone), then add
        let set = if ip.is_ipv4() { "knock4" } else { "knock6" };
        let del = json!({"delete": {"element": {"family": "inet", "table": firewall::TABLE, "name": set, "elem": [ip.to_string()]}}});
        if inner.allows.iter().any(|x| x.0 == ip && x.2 > t) {
            let _ = self.backend.apply(vec![del]);
        }
        self.backend.apply(vec![firewall::allow_command(&ip, a.ttl_s)]).map_err(|e| Failure::new("firewall_failed", e))?;
        let peer: String = a.peer.chars().take(64).collect();
        inner.allows.retain(|x| x.0 != ip && x.2 > t);
        inner.allows.push((ip, peer.clone(), t + a.ttl_s));
        inner.recent_allows.push_back(t);
        Ok(json!({"ip": ip.to_string(), "peer": peer, "ttl_s": a.ttl_s, "expires_at": t + a.ttl_s,
                  "ssh_gate": self.cfg.ssh_gate}))
    }

    /// The table as configured, now (serve, with knocking or the gate: the
    /// gate holds from the start, not from the first block).
    pub fn ensure(&self) -> Result<(), String> {
        let mut inner = self.inner.lock().unwrap();
        self.backend.apply(firewall::ensure_commands(&self.layout))?;
        inner.ensured = true;
        Ok(())
    }

    fn block(&self, b: BlockIp) -> Result<Value, Failure> {
        if b.ip.contains('/') {
            return self.block_net(b);
        }
        let ip = parse_ip(&b.ip)?;
        if b.ttl_s == 0 || b.ttl_s > self.cfg.max_ttl_s {
            return Err(Failure::new("bad_request", format!("ttl_s must be 1 to {}", self.cfg.max_ttl_s)));
        }
        self.lockout_check(&ip)?;
        let t = now();
        let mut inner = self.inner.lock().unwrap();
        inner.state.prune(t);
        while inner.recent.front().is_some_and(|x| *x + 60 <= t) {
            inner.recent.pop_front();
        }
        if inner.recent.len() >= self.cfg.max_blocks_per_minute {
            return Err(Failure::new("limit", format!("more than {} blocks a minute", self.cfg.max_blocks_per_minute)));
        }
        let dirs = b.direction.each();
        let new = dirs.iter().filter(|d| !inner.state.contains(&ip.to_string(), d.name())).count();
        if inner.state.blocks.len() + new > self.cfg.max_active_blocks {
            return Err(Failure::new("limit", format!("{} blocks are active already", inner.state.blocks.len())));
        }
        if !inner.ensured {
            self.backend.apply(firewall::ensure_commands(&self.layout)).map_err(|e| Failure::new("firewall_failed", e))?;
            inner.ensured = true;
        }
        // a block that exists already gets its new timeout: delete then add
        let mut cmds = vec![];
        for d in &dirs {
            if inner.state.contains(&ip.to_string(), d.name()) {
                cmds.push(firewall::delete_command(&ip, *d));
            }
            cmds.push(firewall::add_command(&ip, *d, b.ttl_s));
        }
        self.backend.apply(cmds).map_err(|e| Failure::new("firewall_failed", e))?;
        let expires_at = t + b.ttl_s;
        let reason: String = b.reason.chars().take(500).collect();
        for d in &dirs {
            inner.state.put(Block { ip: ip.to_string(), direction: d.name().into(), expires_at, created_at: t, reason: reason.clone() });
        }
        inner.recent.push_back(t);
        if let Err(e) = inner.state.save(&self.cfg.state_file) {
            eprintln!("{}", json!({"time": t, "warning": "cannot save the state file", "error": e}));
        }
        Ok(json!({"ip": ip.to_string(), "direction": b.direction.name(), "ttl_s": b.ttl_s, "expires_at": expires_at}))
    }

    fn unblock(&self, u: UnblockIp) -> Result<Value, Failure> {
        if u.ip.contains('/') {
            let c = parse_net(&u.ip)?;
            let key = format!("{}/{}", c.network(), c.prefix);
            let mut inner = self.inner.lock().unwrap();
            let removed = inner.state.remove(&key, "in");
            if removed {
                let _ = self.backend.apply(vec![firewall::delete_net_command(&c)]);
            }
            if let Err(e) = inner.state.save(&self.cfg.state_file) {
                eprintln!("{}", json!({"time": now(), "warning": "cannot save the state file", "error": e}));
            }
            return Ok(json!({"ip": key, "removed": if removed { vec!["in"] } else { vec![] }}));
        }
        let ip = parse_ip(&u.ip)?;
        let mut inner = self.inner.lock().unwrap();
        let mut removed = vec![];
        for d in u.direction.each() {
            if inner.state.remove(&ip.to_string(), d.name()) {
                // the kernel may have expired it already: that is not an error
                let _ = self.backend.apply(vec![firewall::delete_command(&ip, d)]);
                removed.push(d.name());
            }
        }
        if let Err(e) = inner.state.save(&self.cfg.state_file) {
            eprintln!("{}", json!({"time": now(), "warning": "cannot save the state file", "error": e}));
        }
        Ok(json!({"ip": ip.to_string(), "removed": removed}))
    }

    /// A source range (a network attacking together): inbound only, a /24
    /// (IPv4) or /48 (IPv6) at most, never covering what lockout_check
    /// protects, private or reserved space.
    fn block_net(&self, b: BlockIp) -> Result<Value, Failure> {
        let c = parse_net(&b.ip)?;
        if b.direction.name() != "in" {
            return Err(Failure::new("bad_request", "a range is blocked inbound only (direction in)"));
        }
        if b.ttl_s == 0 || b.ttl_s > self.cfg.max_ttl_s {
            return Err(Failure::new("bad_request", format!("ttl_s must be 1 to {}", self.cfg.max_ttl_s)));
        }
        self.lockout_check_net(&c)?;
        let key = format!("{}/{}", c.network(), c.prefix);
        let t = now();
        let mut inner = self.inner.lock().unwrap();
        inner.state.prune(t);
        while inner.recent.front().is_some_and(|x| *x + 60 <= t) {
            inner.recent.pop_front();
        }
        if inner.recent.len() >= self.cfg.max_blocks_per_minute {
            return Err(Failure::new("limit", format!("more than {} blocks a minute", self.cfg.max_blocks_per_minute)));
        }
        let exists = inner.state.contains(&key, "in");
        if !exists && inner.state.blocks.len() + 1 > self.cfg.max_active_blocks {
            return Err(Failure::new("limit", format!("{} blocks are active already", inner.state.blocks.len())));
        }
        if !inner.ensured {
            self.backend.apply(firewall::ensure_commands(&self.layout)).map_err(|e| Failure::new("firewall_failed", e))?;
            inner.ensured = true;
        }
        let mut cmds = vec![];
        if exists {
            cmds.push(firewall::delete_net_command(&c));
        }
        cmds.push(firewall::add_net_command(&c, b.ttl_s));
        self.backend.apply(cmds).map_err(|e| Failure::new("firewall_failed", e))?;
        let reason: String = b.reason.chars().take(500).collect();
        inner.state.put(Block { ip: key.clone(), direction: "in".into(), expires_at: t + b.ttl_s, created_at: t, reason });
        inner.recent.push_back(t);
        if let Err(e) = inner.state.save(&self.cfg.state_file) {
            eprintln!("{}", json!({"time": t, "warning": "cannot save the state file", "error": e}));
        }
        Ok(json!({"ip": key, "direction": "in", "ttl_s": b.ttl_s, "expires_at": t + b.ttl_s}))
    }

    fn lockout_check_net(&self, c: &Cidr) -> Result<(), Failure> {
        let refuse = |why: String| Err(Failure::new("lockout", why));
        let net = format!("{}/{}", c.network(), c.prefix);
        if let Some(r) = reserved(c) {
            return refuse(format!("{} is {}: a range block is for the internet", net, r));
        }
        if let Some(a) = own_addresses().into_iter().map(normalise).find(|a| c.contains(a)) {
            return refuse(format!("{} holds this host's own address {}", net, a));
        }
        if let Some(n) = self.never.iter().find(|n| n.addr.is_ipv4() == c.addr.is_ipv4() && (n.contains(&c.network()) || c.contains(&n.network()))) {
            return refuse(format!("{} overlaps never_block ({}/{})", net, n.addr, n.prefix));
        }
        if let Some(p) = (self.peers)().into_iter().find(|p| c.contains(p)) {
            return refuse(format!("{} holds {}, which has a live SSH, login or VPN session to this host", net, p));
        }
        Ok(())
    }

    /// Never cut the owner off (FR-RE-06).
    fn lockout_check(&self, ip: &IpAddr) -> Result<(), Failure> {
        let refuse = |why: String| Err(Failure::new("lockout", why));
        if ip.is_loopback() {
            return refuse(format!("{} is loopback", ip));
        }
        if own_addresses().iter().any(|a| normalise(*a) == *ip) {
            return refuse(format!("{} is this host's own address", ip));
        }
        if let Some(c) = self.never.iter().find(|c| c.contains(ip)) {
            return refuse(format!("{} is in never_block ({}/{})", ip, c.addr, c.prefix));
        }
        if (self.peers)().contains(ip) {
            return refuse(format!("{} has a live SSH, login or VPN session to this host", ip));
        }
        Ok(())
    }

    /// After a reboot: the table again, and every block with its remaining time.
    pub fn restore(&self) -> Result<usize, String> {
        let t = now();
        let mut inner = self.inner.lock().unwrap();
        inner.state.prune(t);
        let mut cmds = firewall::ensure_commands(&self.layout);
        for b in &inner.state.blocks {
            if b.ip.contains('/') {
                if let Ok(c) = Cidr::parse(&b.ip) {
                    cmds.push(firewall::add_net_command(&c, b.expires_at - t));
                }
            } else if let (Ok(ip), Some(d)) = (b.ip.parse::<IpAddr>(), dir_of(&b.direction)) {
                cmds.push(firewall::add_command(&ip, d, b.expires_at - t));
            }
        }
        self.backend.apply(cmds)?;
        inner.ensured = true;
        inner.state.save(&self.cfg.state_file)?;
        Ok(inner.state.blocks.len())
    }

    /// Console recovery: Antodon's table and every block go.
    pub fn flush(&self) -> Result<(), String> {
        let mut inner = self.inner.lock().unwrap();
        if self.backend.table_present() {
            self.backend.apply(firewall::flush_commands())?;
        }
        inner.state.blocks.clear();
        inner.ensured = false;
        inner.state.save(&self.cfg.state_file)
    }
}

fn dir_of(s: &str) -> Option<Direction> {
    match s {
        "in" => Some(Direction::In),
        "out" => Some(Direction::Out),
        _ => None,
    }
}

/// "203.0.113.0/24": a range of at most 256 IPv4 addresses (/24..=/32) or a
/// /48 of IPv6 (/48..=/128).
fn parse_net(s: &str) -> Result<Cidr, Failure> {
    let c = Cidr::parse(s.trim()).map_err(|e| Failure::new("bad_request", e))?;
    let (min, max) = if c.addr.is_ipv4() { (24, 32) } else { (48, 128) };
    if c.prefix < min || c.prefix > max {
        return Err(Failure::new("bad_request", format!("a range is a /{} to /{}: {}", min, max, s)));
    }
    Ok(c)
}

/// Space no range block may cover: loopback, private, link-local, shared,
/// documentation-free reserved networks.
fn reserved(c: &Cidr) -> Option<&'static str> {
    const R: &[(&str, &str)] = &[("127.0.0.0/8", "loopback"), ("10.0.0.0/8", "private"), ("172.16.0.0/12", "private"),
        ("192.168.0.0/16", "private"), ("100.64.0.0/10", "shared address space"), ("169.254.0.0/16", "link-local"),
        ("0.0.0.0/8", "reserved"), ("224.0.0.0/3", "multicast or reserved"), ("::1/128", "loopback"),
        ("fc00::/7", "private"), ("fe80::/10", "link-local"), ("ff00::/8", "multicast"), ("::/96", "reserved")];
    R.iter().find_map(|(n, why)| {
        let r = Cidr::parse(n).ok()?;
        (r.addr.is_ipv4() == c.addr.is_ipv4() && (r.contains(&c.network()) || c.contains(&r.network()))).then_some(*why)
    })
}

fn parse_ip(s: &str) -> Result<IpAddr, Failure> {
    let ip = normalise(s.trim().parse::<IpAddr>().map_err(|_| Failure::new("bad_request", format!("not an IP address: {}", s)))?);
    let unusable = match ip {
        IpAddr::V4(v4) => v4.is_unspecified() || v4.is_multicast() || v4.is_broadcast(),
        IpAddr::V6(v6) => v6.is_unspecified() || v6.is_multicast(),
    };
    if unusable {
        return Err(Failure::new("bad_request", format!("not a unicast address: {}", ip)));
    }
    Ok(ip)
}

// -- The socket ---------------------------------------------------------------

pub fn serve(helper: Arc<Helper>) -> Result<(), String> {
    let path = helper.cfg.socket.clone();
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("{}: {}", dir.display(), e))?;
    }
    let _ = std::fs::remove_file(&path);
    let listener = UnixListener::bind(&path).map_err(|e| format!("{}: {}", path.display(), e))?;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o660)).map_err(|e| e.to_string())?;
    if let Some(g) = helper.cfg.socket_group.as_deref().filter(|g| !g.is_empty()) {
        chown_group(&path, g)?;
    }
    eprintln!("{}", json!({"time": now(), "listening": path.display().to_string()}));
    let active = Arc::new(AtomicUsize::new(0));
    for conn in listener.incoming() {
        let Ok(stream) = conn else { continue };
        if active.load(Ordering::SeqCst) >= MAX_CONNECTIONS {
            continue; // dropped: too many at once
        }
        let (h, a) = (helper.clone(), active.clone());
        a.fetch_add(1, Ordering::SeqCst);
        std::thread::spawn(move || {
            connection(&h, stream);
            a.fetch_sub(1, Ordering::SeqCst);
        });
    }
    Ok(())
}

fn connection(h: &Helper, mut stream: UnixStream) {
    let uid = match peer_uid(&stream) {
        Some(u) => u,
        None => return,
    };
    if uid != 0 && uid != h.cfg.allowed_uid {
        let f = Failure::new("not_permitted", format!("uid {} may not use this helper", uid));
        let _ = writeln!(stream, "{}", protocol::error(&Value::Null, &f));
        eprintln!("{}", json!({"time": now(), "peer_uid": uid, "ok": false, "error": "not_permitted"}));
        return;
    }
    let reader = match stream.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    };
    let mut reader = BufReader::new(reader);
    loop {
        let mut line = String::new();
        match (&mut reader).take(MAX_LINE + 1).read_line(&mut line) {
            Ok(0) | Err(_) => return,
            Ok(n) if n as u64 > MAX_LINE => {
                let _ = writeln!(stream, "{}", protocol::error(&Value::Null, &Failure::new("bad_request", "line too long")));
                return;
            }
            Ok(_) => {
                let resp = h.handle_line(line.trim_end(), uid);
                if writeln!(stream, "{}", resp).is_err() {
                    return;
                }
            }
        }
    }
}

fn peer_uid(stream: &UnixStream) -> Option<u32> {
    let mut cred = libc::ucred { pid: 0, uid: 0, gid: 0 };
    let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    let r = unsafe {
        libc::getsockopt(stream.as_raw_fd(), libc::SOL_SOCKET, libc::SO_PEERCRED,
                         &mut cred as *mut _ as *mut libc::c_void, &mut len)
    };
    if r == 0 { Some(cred.uid) } else { None }
}

fn chown_group(path: &std::path::Path, group: &str) -> Result<(), String> {
    let cname = std::ffi::CString::new(group).map_err(|e| e.to_string())?;
    let gr = unsafe { libc::getgrnam(cname.as_ptr()) };
    if gr.is_null() {
        return Err(format!("no group {}", group));
    }
    let gid = unsafe { (*gr).gr_gid };
    // Run as the unit does (Group=_antodon), the socket already has the group:
    // no chown, which needs CAP_CHOWN the unit does not grant (found on the
    // first real install: the helper exited in a loop).
    use std::os::unix::fs::MetadataExt;
    if std::fs::metadata(path).map(|m| m.gid() == gid).unwrap_or(false) {
        return Ok(());
    }
    let cpath = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()).map_err(|e| e.to_string())?;
    if unsafe { libc::chown(cpath.as_ptr(), u32::MAX, gid) } != 0 {
        return Err(format!("cannot give {} to group {}: {}", path.display(), group, std::io::Error::last_os_error()));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::firewall::DryRun;
    use std::path::PathBuf;

    struct T {
        dir: PathBuf,
    }
    impl Drop for T {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    fn setup(name: &str, per_minute: usize, max_active: usize) -> (Helper, T) {
        let dir = std::env::temp_dir().join(format!("helper-{}-{}", name, std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let cfg = Config {
            never_block: vec!["10.0.0.0/8".into()],
            max_blocks_per_minute: per_minute,
            max_active_blocks: max_active,
            max_ttl_s: 86_400,
            state_file: dir.join("blocks.json"),
            backend: format!("dry-run:{}", dir.join("nft.jsonl").display()),
            ..Config::default()
        };
        let backend = Box::new(DryRun { file: dir.join("nft.jsonl"), present: Mutex::new(false) });
        let peers: PeersFn = Box::new(|| ["198.51.100.7".parse().unwrap()].into_iter().collect());
        (Helper::new(cfg, backend, peers).unwrap(), T { dir })
    }

    fn line(h: &Helper, s: &str) -> Value {
        h.handle_line(s, 1000)
    }

    fn code(v: &Value) -> &str {
        v["error"]["code"].as_str().unwrap_or("")
    }

    fn nft_log(t: &T) -> String {
        std::fs::read_to_string(t.dir.join("nft.jsonl")).unwrap_or_default()
    }

    #[test]
    fn blocks_and_records() {
        let (h, t) = setup("block", 10, 10);
        let r = line(&h, r#"{"id":1,"action":"block_ip","params":{"ip":"203.0.113.9","ttl_s":3600,"reason":"ssh brute force"}}"#);
        assert_eq!(r["ok"], true, "{}", r);
        assert_eq!(r["id"], 1);
        let log = nft_log(&t);
        assert!(log.contains(r#""add":{"table""#), "the table is created first");
        assert!(log.contains(r#""elem":{"timeout":3600,"val":"203.0.113.9"}"#), "{}", log);
        let saved = State::load(&t.dir.join("blocks.json"));
        assert_eq!(saved.blocks.len(), 1);
        assert_eq!(saved.blocks[0].reason, "ssh brute force");
        // again: a new timeout, still one block
        let r = line(&h, r#"{"id":2,"action":"block_ip","params":{"ip":"203.0.113.9","ttl_s":7200}}"#);
        assert_eq!(r["ok"], true);
        assert!(nft_log(&t).contains(r#""delete":{"element""#));
        assert_eq!(State::load(&t.dir.join("blocks.json")).blocks.len(), 1);
        // both directions
        line(&h, r#"{"action":"block_ip","params":{"ip":"2001:db8::66","ttl_s":60,"direction":"both"}}"#);
        assert!(nft_log(&t).contains(r#""name":"out6""#));
        let st = line(&h, r#"{"action":"firewall_state"}"#);
        assert_eq!(st["result"]["blocks"].as_array().unwrap().len(), 3);
        assert_eq!(st["result"]["table_present"], true);
    }

    fn setup_knock(name: &str, gate: bool) -> (Helper, T) {
        let (h, t) = setup(name, 10, 10);
        let cfg = Config { knock_port: Some(62201), ssh_gate: gate, ..h.cfg.clone() };
        let backend = Box::new(DryRun { file: t.dir.join("nft.jsonl"), present: Mutex::new(false) });
        (Helper::new(cfg, backend, Box::new(HashSet::new)).unwrap(), t)
    }

    #[test]
    fn knocks_open_ssh() {
        // off unless configured
        let (h, _t) = setup("noknock", 10, 10);
        assert_eq!(code(&line(&h, r#"{"action":"allow_ssh","params":{"ip":"198.51.100.20","ttl_s":60}}"#)), "not_configured");
        assert_eq!(code(&line(&h, r#"{"action":"knock_take"}"#)), "not_configured");
        let (h, t) = setup_knock("knock", true);
        h.ensure().unwrap();
        let log = nft_log(&t);
        assert!(log.contains(r#""log":{"group":7419}"#) && log.contains(r#""right":"@knock4""#) && log.contains(r#""right":"new""#));
        assert!(log.contains(r#"{"prefix":{"addr":"10.0.0.0","len":8}}"#), "never_block is let in: {}", log);
        let r = line(&h, r#"{"action":"allow_ssh","params":{"ip":"198.51.100.20","ttl_s":120,"peer":"lab-b"}}"#);
        assert_eq!(r["ok"], true, "{}", r);
        assert!(nft_log(&t).contains(r#""name":"knock4","table":"antodon"}"#) || nft_log(&t).contains(r#""knock4""#));
        assert!(nft_log(&t).contains(r#""elem":{"timeout":120,"val":"198.51.100.20"}"#));
        let st = line(&h, r#"{"action":"firewall_state"}"#);
        assert_eq!(st["result"]["knock"]["allowed"][0]["peer"], "lab-b");
        assert_eq!(st["result"]["knock"]["ssh_gate"], true);
        // the helper's limits: ttl, a blocked address, bad params
        assert_eq!(code(&line(&h, r#"{"action":"allow_ssh","params":{"ip":"198.51.100.20","ttl_s":301}}"#)), "bad_request");
        line(&h, r#"{"action":"block_ip","params":{"ip":"203.0.113.50","ttl_s":60}}"#);
        assert_eq!(code(&line(&h, r#"{"action":"allow_ssh","params":{"ip":"203.0.113.50","ttl_s":60}}"#)), "blocked");
        assert_eq!(code(&line(&h, r#"{"action":"allow_ssh","params":{"ip":"198.51.100.20","ttl_s":60,"cmd":"x"}}"#)), "bad_request");
        // the queue, through the protocol
        h.knocks.push(knock::Packet { src: "192.0.2.4".parse().unwrap(), dport: 62201, data: vec![1, 2] }, now());
        let k = line(&h, r#"{"action":"knock_take","params":{"wait_ms":10}}"#);
        assert_eq!(k["result"]["knocks"][0]["src"], "192.0.2.4");
        assert_eq!(k["result"]["knocks"][0]["data"], "0102");
    }

    #[test]
    fn range_blocks() {
        let (h, t) = setup("ranges", 10, 10);
        let r = line(&h, r#"{"action":"block_ip","params":{"ip":"198.19.203.17/24","ttl_s":3600,"reason":"scanner farm"}}"#);
        assert_eq!(r["ok"], true, "{}", r);
        assert_eq!(r["result"]["ip"], "198.19.203.0/24");
        assert!(nft_log(&t).contains(r#"{"elem":{"timeout":3600,"val":{"prefix":{"addr":"198.19.203.0","len":24}}}}"#), "{}", nft_log(&t));
        assert_eq!(State::load(&t.dir.join("blocks.json")).blocks[0].ip, "198.19.203.0/24");
        assert_eq!(line(&h, r#"{"action":"block_ip","params":{"ip":"2001:db8:7::/48","ttl_s":60}}"#)["ok"], true);
        // refused: too large, outbound, private, overlapping never_block (10.0.0.0/8 in setup), a live session (198.51.100.7)
        for (ip, code) in [("198.19.0.0/16", "bad_request"), ("2001:db8::/32", "bad_request"), ("192.168.1.0/24", "lockout"),
                           ("10.1.2.0/24", "lockout"), ("198.51.100.0/24", "lockout"), ("127.0.0.0/24", "lockout")] {
            let r = line(&h, &format!(r#"{{"action":"block_ip","params":{{"ip":"{}","ttl_s":60}}}}"#, ip));
            assert_eq!(code_of(&r), code, "{}: {}", ip, r);
        }
        assert_eq!(code_of(&line(&h, r#"{"action":"block_ip","params":{"ip":"203.0.113.0/24","ttl_s":60,"direction":"out"}}"#)), "bad_request");
        // unblocked
        let u = line(&h, r#"{"action":"unblock_ip","params":{"ip":"198.19.203.0/24"}}"#);
        assert_eq!(u["result"]["removed"][0], "in", "{}", u);
        assert!(nft_log(&t).contains(r#""delete":{"element""#));
        assert_eq!(State::load(&t.dir.join("blocks.json")).blocks.len(), 1);
    }

    fn code_of(v: &Value) -> String {
        v["error"]["code"].as_str().unwrap_or("ok").to_string()
    }

    #[test]
    fn never_cuts_the_owner_off() {
        let (h, _t) = setup("lockout", 10, 10);
        let own = own_addresses().into_iter().map(normalise).find(|a| !a.is_loopback());
        let mut ips = vec!["127.0.0.1".to_string(), "::1".into(), "10.20.30.40".into(), "198.51.100.7".into(),
                           "::ffff:198.51.100.7".into()];
        if let Some(a) = own {
            ips.push(a.to_string());
        }
        for ip in ips {
            let r = line(&h, &format!(r#"{{"action":"block_ip","params":{{"ip":"{}","ttl_s":60}}}}"#, ip));
            assert_eq!(code(&r), "lockout", "{} → {}", ip, r);
        }
    }

    #[test]
    fn refuses_bad_requests() {
        let (h, _t) = setup("bad", 10, 10);
        for (req, want) in [
            (r#"{"action":"block_ip","params":{"ip":"203.0.113.9","ttl_s":0}}"#, "bad_request"),
            (r#"{"action":"block_ip","params":{"ip":"203.0.113.9","ttl_s":86401}}"#, "bad_request"),
            (r#"{"action":"block_ip","params":{"ip":"0.0.0.0","ttl_s":60}}"#, "bad_request"),
            (r#"{"action":"block_ip","params":{"ip":"224.0.0.1","ttl_s":60}}"#, "bad_request"),
            (r#"{"action":"block_ip","params":{"ip":"evil; rm -rf /","ttl_s":60}}"#, "bad_request"),
            (r#"{"action":"run","params":{"cmd":"id"}}"#, "unknown_action"),
            (r#"not json"#, "bad_request"),
        ] {
            assert_eq!(code(&line(&h, req)), want, "{}", req);
        }
    }

    #[test]
    fn limits() {
        let (h, _t) = setup("rate", 3, 100);
        for i in 1..=3 {
            assert_eq!(line(&h, &format!(r#"{{"action":"block_ip","params":{{"ip":"203.0.113.{}","ttl_s":60}}}}"#, i))["ok"], true);
        }
        assert_eq!(code(&line(&h, r#"{"action":"block_ip","params":{"ip":"203.0.113.4","ttl_s":60}}"#)), "limit");
        let (h2, _t2) = setup("active", 100, 2);
        line(&h2, r#"{"action":"block_ip","params":{"ip":"203.0.113.1","ttl_s":60}}"#);
        line(&h2, r#"{"action":"block_ip","params":{"ip":"203.0.113.2","ttl_s":60}}"#);
        assert_eq!(code(&line(&h2, r#"{"action":"block_ip","params":{"ip":"203.0.113.3","ttl_s":60}}"#)), "limit");
        // renewing an existing block is not a new one
        assert_eq!(line(&h2, r#"{"action":"block_ip","params":{"ip":"203.0.113.2","ttl_s":120}}"#)["ok"], true);
    }

    #[test]
    fn unblock_restore_flush() {
        let (h, t) = setup("restore", 10, 10);
        line(&h, r#"{"action":"block_ip","params":{"ip":"203.0.113.9","ttl_s":3600}}"#);
        line(&h, r#"{"action":"block_ip","params":{"ip":"192.0.2.50","ttl_s":3600}}"#);
        let r = line(&h, r#"{"action":"unblock_ip","params":{"ip":"192.0.2.50"}}"#);
        assert_eq!(r["result"]["removed"], json!(["in"]));
        assert_eq!(line(&h, r#"{"action":"unblock_ip","params":{"ip":"192.0.2.99"}}"#)["result"]["removed"], json!([]));
        drop(h);
        // "after a reboot": a new helper on the same state file puts the block back
        std::fs::remove_file(t.dir.join("nft.jsonl")).unwrap();
        let backend = Box::new(DryRun { file: t.dir.join("nft.jsonl"), present: Mutex::new(false) });
        let cfg = Config { state_file: t.dir.join("blocks.json"), ..Config::default() };
        let h2 = Helper::new(cfg, backend, Box::new(HashSet::new)).unwrap();
        assert_eq!(h2.restore().unwrap(), 1);
        let log = nft_log(&t);
        assert!(log.contains(r#""add":{"table""#) && log.contains("203.0.113.9") && !log.contains("192.0.2.50"));
        h2.flush().unwrap();
        assert!(nft_log(&t).contains(r#""delete":{"table""#));
        assert!(State::load(&t.dir.join("blocks.json")).blocks.is_empty());
    }
}
