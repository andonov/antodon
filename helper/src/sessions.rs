// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// Where the owner is connected from right now (spec FR-RE-06): the peers
// of authenticated SSH connections, the remote hosts of logged-in sessions
// in utmp, and the real addresses of connected OpenVPN clients (vpn_peers:
// whoever reaches this host through its VPN would lose all of it with a
// block on that address; found on a production server, where the admin's own SSH
// runs inside the tunnel).
//
// An established TCP connection to sshd is not yet a session: an attacker
// guessing passwords holds one too, and counting it would protect every
// brute-forcing address from being blocked (found in the lab). Telling
// them apart by the sshd process that owns the socket needs CAP_SYS_PTRACE,
// which the helper does not have. Instead: sshd closes any connection that
// has not authenticated within LoginGraceTime (sshd_config, 120 s by
// default), so a connection older than that is an authenticated one. The
// helper samples the connections (Tracker) to know their age; those it
// finds when it starts count as old (the safe side). LoginGraceTime 0 (no
// limit): every established connection counts. utmp logins count at once. sshd's ports come
// from helper.toml, from sshd's own configuration (Port and ListenAddress
// in sshd_config and its drop-ins; ListenStream in ssh.socket, how 24.04
// starts sshd), and, where /proc allows it (CAP_SYS_PTRACE, which the
// systemd unit does not grant), from the sockets sshd processes hold.

use crate::net::{normalise, proc_net_line};
use std::collections::{HashMap, HashSet};
use std::sync::Mutex;
use std::fs;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::path::{Path, PathBuf};

const ESTABLISHED: u8 = 0x01;
const LISTEN: u8 = 0x0A;

pub struct Roots<'a> {
    pub proc: &'a Path,
    pub utmp: &'a Path,
    /// "/" in production; a temp dir in tests (etc/ssh, lib/systemd, ...)
    pub root: &'a Path,
}

pub fn default_roots() -> Roots<'static> {
    Roots { proc: Path::new("/proc"), utmp: Path::new("/var/run/utmp"), root: Path::new("/") }
}

/// Established connections to sshd's ports now: (socket inode, peer).
pub fn ssh_connections(roots: &Roots, configured_ports: &[u16]) -> Vec<(u64, IpAddr)> {
    let tables: Vec<String> = ["net/tcp", "net/tcp6"]
        .iter()
        .filter_map(|f| fs::read_to_string(roots.proc.join(f)).ok())
        .collect();
    let mut ports: HashSet<u16> = configured_ports.iter().copied().collect();
    ports.extend(sshd_config_ports(roots.root));
    ports.extend(sshd_listening_ports(roots.proc, &tables));
    tables
        .iter()
        .flat_map(|t| t.lines().skip(1))
        .filter_map(proc_net_line)
        .filter(|(local, _, st, _)| *st == ESTABLISHED && ports.contains(&local.1))
        .map(|(_, remote, _, inode)| (inode, remote.0))
        .collect()
}

/// When each SSH connection was first seen, to know its age.
pub struct Tracker {
    started: u64,
    seen: Mutex<HashMap<u64, u64>>,
}

impl Tracker {
    /// Connections present at start count as old.
    pub fn new(now: u64, present: &[(u64, IpAddr)]) -> Tracker {
        let seen = present.iter().map(|(i, _)| (*i, 0)).collect();
        Tracker { started: now, seen: Mutex::new(seen) }
    }

    /// Record what is open now; forget what closed.
    pub fn sample(&self, now: u64, conns: &[(u64, IpAddr)]) {
        let mut seen = self.seen.lock().unwrap_or_else(|e| e.into_inner());
        let open: HashSet<u64> = conns.iter().map(|(i, _)| *i).collect();
        seen.retain(|i, _| open.contains(i));
        for (i, _) in conns {
            seen.entry(*i).or_insert(now);
        }
    }

    /// The peers of connections that have outlived sshd's grace time (an
    /// unauthenticated connection never does); grace 0: all of them.
    pub fn sessions(&self, now: u64, grace_s: u64, conns: &[(u64, IpAddr)]) -> HashSet<IpAddr> {
        self.sample(now, conns);
        let seen = self.seen.lock().unwrap_or_else(|e| e.into_inner());
        conns
            .iter()
            .filter(|(i, _)| {
                let first = seen.get(i).copied().unwrap_or(now);
                grace_s == 0 || first < self.started || now.saturating_sub(first) > grace_s
            })
            .map(|(_, ip)| *ip)
            .collect()
    }
}

/// Addresses with a live SSH or login session to this host.
pub fn live_peers(roots: &Roots, configured_ports: &[u16], tracker: &Tracker, now: u64) -> HashSet<IpAddr> {
    let conns = ssh_connections(roots, configured_ports);
    let mut peers = tracker.sessions(now, login_grace_time(roots.root), &conns);
    peers.extend(utmp_hosts(roots.utmp));
    peers
}

/// sshd's LoginGraceTime in seconds (sshd_config, then its drop-ins; the
/// first value wins, as in sshd): 120, 2m, 1h; 0 is no limit. Default 120.
pub fn login_grace_time(root: &Path) -> u64 {
    // Ubuntu's sshd_config includes sshd_config.d at its top: the drop-ins
    // come first, and sshd keeps the first value it reads
    let mut files = conf_files(&root.join("etc/ssh/sshd_config.d"));
    files.push(root.join("etc/ssh/sshd_config"));
    for f in files {
        for line in fs::read_to_string(&f).unwrap_or_default().lines() {
            let mut it = line.split_whitespace();
            if let (Some(k), Some(v)) = (it.next(), it.next()) {
                if k.eq_ignore_ascii_case("logingracetime") {
                    if let Some(s) = duration_s(v) {
                        return s;
                    }
                }
            }
        }
    }
    120
}

/// sshd's time format: 90, 90s, 2m, 1h30m.
fn duration_s(v: &str) -> Option<u64> {
    let (mut total, mut num) = (0u64, String::new());
    for c in v.chars() {
        if c.is_ascii_digit() {
            num.push(c);
        } else {
            let n: u64 = num.parse().ok()?;
            num.clear();
            total += n * match c.to_ascii_lowercase() { 's' => 1, 'm' => 60, 'h' => 3600, 'd' => 86_400, 'w' => 604_800, _ => return None };
        }
    }
    if !num.is_empty() {
        total += num.parse::<u64>().ok()?;
    }
    Some(total)
}

/// Ports in sshd's configuration: sshd_config and sshd_config.d/*.conf
/// (Port, ListenAddress host:port), and ssh.socket with its drop-ins
/// (ListenStream; an empty ListenStream= resets the list). None found: 22.
pub fn sshd_config_ports(root: &Path) -> Vec<u16> {
    let mut ports = vec![];
    let mut files = vec![root.join("etc/ssh/sshd_config")];
    files.extend(conf_files(&root.join("etc/ssh/sshd_config.d")));
    for f in files {
        for line in fs::read_to_string(&f).unwrap_or_default().lines() {
            let mut it = line.split_whitespace();
            match (it.next().map(|k| k.to_ascii_lowercase()), it.next()) {
                (Some(k), Some(v)) if k == "port" => ports.extend(v.parse::<u16>().ok()),
                (Some(k), Some(v)) if k == "listenaddress" => ports.extend(last_port(v)),
                _ => {}
            }
        }
    }
    let mut socket: Vec<u16> = vec![];
    let mut units = vec![];
    for dir in ["usr/lib/systemd/system", "lib/systemd/system", "etc/systemd/system"] {
        units.push(root.join(dir).join("ssh.socket"));
    }
    units.extend(conf_files(&root.join("etc/systemd/system/ssh.socket.d")));
    for f in units {
        for line in fs::read_to_string(&f).unwrap_or_default().lines() {
            if let Some(v) = line.trim().strip_prefix("ListenStream=") {
                if v.trim().is_empty() {
                    socket.clear();
                } else {
                    socket.extend(last_port(v.trim()));
                }
            }
        }
    }
    ports.extend(socket);
    if ports.is_empty() {
        ports.push(22);
    }
    ports.sort();
    ports.dedup();
    ports
}

fn conf_files(dir: &Path) -> Vec<std::path::PathBuf> {
    let mut v: Vec<_> = fs::read_dir(dir)
        .map(|d| d.flatten().map(|e| e.path()).filter(|p| p.extension().is_some_and(|x| x == "conf")).collect())
        .unwrap_or_default();
    v.sort();
    v
}

/// "22", "0.0.0.0:22", "[::]:2222" → the port.
fn last_port(v: &str) -> Option<u16> {
    v.rsplit(':').next()?.trim().parse().ok()
}

/// Ports of listening sockets owned by a process named sshd.
fn sshd_listening_ports(proc: &Path, tables: &[String]) -> Vec<u16> {
    let listen: Vec<(u64, u16)> = tables
        .iter()
        .flat_map(|t| t.lines().skip(1))
        .filter_map(proc_net_line)
        .filter(|(_, _, st, _)| *st == LISTEN)
        .map(|(local, _, _, inode)| (inode, local.1))
        .collect();
    if listen.is_empty() {
        return vec![];
    }
    let mut inodes: HashSet<u64> = HashSet::new();
    if let Ok(dir) = fs::read_dir(proc) {
        for e in dir.flatten() {
            let p = e.path();
            let comm = fs::read_to_string(p.join("comm")).unwrap_or_default();
            if comm.trim() != "sshd" {
                continue;
            }
            if let Ok(fds) = fs::read_dir(p.join("fd")) {
                for fd in fds.flatten() {
                    if let Ok(target) = fs::read_link(fd.path()) {
                        let t = target.to_string_lossy();
                        if let Some(n) = t.strip_prefix("socket:[").and_then(|r| r.strip_suffix(']')) {
                            if let Ok(i) = n.parse() {
                                inodes.insert(i);
                            }
                        }
                    }
                }
            }
        }
    }
    listen.into_iter().filter(|(i, _)| inodes.contains(i)).map(|(_, p)| p).collect()
}

// struct utmp on Linux (glibc, 64-bit): 384 bytes; ut_type at 0 (i16),
// ut_host at 76 (256 bytes), ut_addr_v6 at 348 (4 × i32, network order).
const UTMP_SIZE: usize = 384;
const USER_PROCESS: i16 = 7;

/// Remote addresses of logged-in user sessions.
pub fn utmp_hosts(path: &Path) -> Vec<IpAddr> {
    let data = match fs::read(path) {
        Ok(d) => d,
        Err(_) => return vec![],
    };
    data.as_chunks::<UTMP_SIZE>()
        .0
        .iter()
        .filter(|r| i16::from_ne_bytes([r[0], r[1]]) == USER_PROCESS)
        .filter_map(|r| {
            let a = &r[348..364];
            if a.iter().all(|b| *b == 0) {
                // no address recorded: maybe the host field holds one
                let host = String::from_utf8_lossy(&r[76..332]);
                host.trim_end_matches('\0').parse().ok().map(normalise)
            } else if a[4..].iter().all(|b| *b == 0) {
                Some(IpAddr::V4(Ipv4Addr::new(a[0], a[1], a[2], a[3])))
            } else {
                let mut b = [0u8; 16];
                b.copy_from_slice(a);
                Some(normalise(IpAddr::V6(Ipv6Addr::from(b))))
            }
        })
        .collect()
}

/// For tests: a utmp record.
/// The real addresses of the clients connected to an OpenVPN server, from
/// its status files (`status` in its configuration; versions 1 to 3, the
/// CLIENT_LIST rows): "udp4:203.0.113.5:24214", "203.0.113.5:24214",
/// "udp6:2001:db8::5:24214", "[2001:db8::5]:24214". A missing file is none.
pub fn vpn_peers(files: &[PathBuf]) -> HashSet<IpAddr> {
    files
        .iter()
        .filter_map(|f| std::fs::read_to_string(f).ok())
        .flat_map(|text| text.lines().filter_map(vpn_line).collect::<Vec<_>>())
        .collect()
}

fn vpn_line(l: &str) -> Option<IpAddr> {
    // v2/v3: CLIENT_LIST,<cn>,<real address>,... (v3 separates with tabs);
    // v1: <cn>,<real address>,<bytes>,... under "Common Name,Real Address"
    let fields: Vec<&str> = l.split([',', '\t']).collect();
    let real = match fields.as_slice() {
        ["CLIENT_LIST", _, real, ..] => *real,
        [_, real, bytes, ..] if bytes.chars().all(|c| c.is_ascii_digit()) && !bytes.is_empty() => *real,
        _ => return None,
    };
    let addr = real.split_once(':').filter(|(p, _)| p.starts_with("udp") || p.starts_with("tcp")).map(|(_, a)| a).unwrap_or(real);
    let host = addr.rsplit_once(':').map(|(h, _)| h).unwrap_or(addr);
    host.trim_start_matches('[').trim_end_matches(']').parse::<IpAddr>().ok().map(normalise)
}

#[cfg(test)]
pub fn utmp_record(kind: i16, host: &str, addr: Option<IpAddr>) -> Vec<u8> {
    let mut r = vec![0u8; UTMP_SIZE];
    r[0..2].copy_from_slice(&kind.to_ne_bytes());
    r[76..76 + host.len()].copy_from_slice(host.as_bytes());
    match addr {
        Some(IpAddr::V4(v4)) => r[348..352].copy_from_slice(&v4.octets()),
        Some(IpAddr::V6(v6)) => r[348..364].copy_from_slice(&v6.octets()),
        None => {}
    }
    r
}

#[cfg(test)]
mod tests {
    #[test]
    fn young_connections_are_not_sessions() {
        let a: IpAddr = "203.0.113.5".parse().unwrap();
        let o: IpAddr = "198.51.100.7".parse().unwrap();
        // the owner's connection is open when the helper starts
        let t = Tracker::new(1000, &[(1, o)]);
        assert_eq!(t.sessions(1000, 120, &[(1, o)]), [o].into_iter().collect());
        // an attacker's connection, 5 s old: not a session
        t.sample(1010, &[(1, o), (2, a)]);
        assert!(!t.sessions(1015, 120, &[(1, o), (2, a)]).contains(&a));
        // a connection that outlives the grace time is one
        assert!(t.sessions(1131, 120, &[(1, o), (2, a)]).contains(&a));
        // closed and reopened (a new socket): young again
        t.sample(1140, &[(1, o)]);
        assert!(!t.sessions(1145, 120, &[(1, o), (3, a)]).contains(&a));
        // LoginGraceTime 0: sshd waits for ever, so every connection counts
        assert!(t.sessions(1146, 0, &[(4, a)]).contains(&a));
    }

    #[test]
    fn grace_time_from_sshd_config() {
        let d = std::env::temp_dir().join(format!("antodon-grace-{}", std::process::id()));
        std::fs::create_dir_all(d.join("etc/ssh/sshd_config.d")).unwrap();
        assert_eq!(login_grace_time(&d), 120);
        std::fs::write(d.join("etc/ssh/sshd_config"), "Include /etc/ssh/sshd_config.d/*.conf\n#LoginGraceTime 2m\nLoginGraceTime 90\n").unwrap();
        assert_eq!(login_grace_time(&d), 90);
        std::fs::write(d.join("etc/ssh/sshd_config.d/10-x.conf"), "LoginGraceTime 1m30s\n").unwrap();
        assert_eq!(login_grace_time(&d), 90);
        std::fs::write(d.join("etc/ssh/sshd_config.d/10-x.conf"), "logingracetime 0\n").unwrap();
        assert_eq!(login_grace_time(&d), 0);
        assert_eq!(duration_s("1h30m"), Some(5400));
        assert_eq!(duration_s("2x"), None);
        std::fs::remove_dir_all(&d).unwrap();
    }

    use super::*;

    #[test]
    fn peers_from_proc_and_utmp() {
        let dir = std::env::temp_dir().join(format!("helper-sessions-{}", std::process::id()));
        let net = dir.join("proc/net");
        fs::create_dir_all(&net).unwrap();
        let hdr = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n";
        // listening :22 and :2222; an ssh session from 198.51.100.7 on 2222 (the configured port),
        // an https connection (not ssh)
        fs::write(net.join("tcp"), format!("{hdr}   0: 00000000:0016 00000000:0000 0A 0:0 00:0 0 0 0 100 1\n   1: 0500000A:08AE 076433C6:D000 01 0:0 00:0 0 0 0 101 1\n   2: 0500000A:01BB 0971000B:A001 01 0:0 00:0 0 0 0 102 1\n")).unwrap();
        fs::write(net.join("tcp6"), hdr).unwrap();
        let utmp = dir.join("utmp");
        let mut u = utmp_record(USER_PROCESS, "203.0.113.4", Some("203.0.113.4".parse().unwrap()));
        u.extend(utmp_record(USER_PROCESS, "2001:db8::9", None));
        u.extend(utmp_record(8, "192.0.2.1", Some("192.0.2.1".parse().unwrap()))); // DEAD_PROCESS
        fs::write(&utmp, u).unwrap();
        let roots = Roots { proc: &dir.join("proc"), utmp: &utmp, root: &dir };
        // the ssh connection was open when the helper started: it counts
        let tracker = Tracker::new(1000, &ssh_connections(&roots, &[2222]));
        let peers = live_peers(&roots, &[2222], &tracker, 1000);
        let want: HashSet<IpAddr> = ["198.51.100.7", "203.0.113.4", "2001:db8::9"].iter().map(|s| s.parse().unwrap()).collect();
        assert_eq!(peers, want);
        // one that opens after the start is not a session yet
        let later = Tracker::new(1000, &[]);
        assert!(!live_peers(&roots, &[2222], &later, 1010).contains(&"198.51.100.7".parse().unwrap()));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn ports_from_sshd_configuration() {
        let dir = std::env::temp_dir().join(format!("helper-sshports-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("etc/ssh/sshd_config.d")).unwrap();
        fs::create_dir_all(dir.join("lib/systemd/system")).unwrap();
        fs::create_dir_all(dir.join("etc/systemd/system/ssh.socket.d")).unwrap();
        assert_eq!(sshd_config_ports(&dir), vec![22], "nothing configured: 22");
        fs::write(dir.join("etc/ssh/sshd_config"), "#Port 99\nPort 2200\nListenAddress 10.0.0.5:2201\n").unwrap();
        fs::write(dir.join("etc/ssh/sshd_config.d/50-x.conf"), "port 2202\n").unwrap();
        fs::write(dir.join("lib/systemd/system/ssh.socket"), "[Socket]\nListenStream=0.0.0.0:22\nListenStream=[::]:22\n").unwrap();
        fs::write(dir.join("etc/systemd/system/ssh.socket.d/override.conf"), "[Socket]\nListenStream=\nListenStream=4022\n").unwrap();
        assert_eq!(sshd_config_ports(&dir), vec![2200, 2201, 2202, 4022]);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn vpn_clients() {
        let d = std::env::temp_dir().join(format!("antodon-vpn-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let v2 = d.join("v2.log");
        std::fs::write(&v2, "TITLE,OpenVPN 2.7.0\nTIME,2026-12-22 22:36:42,1797979002\n\
HEADER,CLIENT_LIST,Common Name,Real Address,Virtual Address\n\
CLIENT_LIST,spark,udp4:198.18.25.110:24214,10.8.0.2,,1,2\n\
CLIENT_LIST,laptop,udp6:2001:db8::5:40000,10.8.0.3,,1,2\n\
CLIENT_LIST,old,198.51.100.9:1194,10.8.0.4,,1,2\n\
ROUTING_TABLE,10.8.0.2,spark,udp4:198.18.25.110:24214,x,1\nEND\n").unwrap();
        let v1 = d.join("v1.log");
        std::fs::write(&v1, "OpenVPN CLIENT LIST\nUpdated,2026-12-22 22:36:42\nCommon Name,Real Address,Bytes Received,Bytes Sent,Connected Since\n\
tablet,[2001:db8::7]:5000,100,200,2026-12-22\nROUTING TABLE\n").unwrap();
        let peers = vpn_peers(&[v2.clone(), v1.clone(), d.join("missing.log")]);
        for a in ["198.18.25.110", "2001:db8::5", "198.51.100.9", "2001:db8::7"] {
            assert!(peers.contains(&a.parse().unwrap()), "{} in {:?}", a, peers);
        }
        assert_eq!(peers.len(), 4);
        std::fs::remove_dir_all(&d).ok();
    }
}
