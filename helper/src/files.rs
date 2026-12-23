// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// The state of the files an attacker changes to stay (file_states, for the
// node's integrity checks): accounts, sudo, SSH, cron, systemd, the loader,
// PAM, shell profiles, the firewall's saved rules, Antodon's own settings.
// Read only; the paths are fixed here, never taken from the request.
//
// Per file: its SHA-256, size, mode, owner, group, mtime, a symlink's target;
// the content for files that hold no secret (at most 64 KB: the node shows
// what changed); for /etc/shadow and /etc/gshadow, per user the SHA-256 of
// the user's line (the node says whose entry changed, never sees a hash).
//
// Reading users' files (authorized_keys, crontabs) needs CAP_DAC_READ_SEARCH
// (read and search, never write) and the unit's ProtectHome=read-only.

use serde_json::{json, Map, Value};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};

const MAX_FILES: usize = 3000;
const MAX_CONTENT: u64 = 64 * 1024;
const MAX_HASHED: u64 = 64 * 1024 * 1024;

/// (pattern, what it is). A "*" matches within one path component.
pub const WATCHED: &[(&str, &str)] = &[
    ("/etc/passwd", "accounts"), ("/etc/group", "accounts"), ("/etc/shadow", "accounts"), ("/etc/gshadow", "accounts"),
    ("/etc/sudoers", "sudo"), ("/etc/sudoers.d/*", "sudo"),
    ("/etc/ssh/sshd_config", "ssh"), ("/etc/ssh/sshd_config.d/*", "ssh"), ("/etc/ssh/ssh_host_*_key.pub", "ssh"),
    ("/root/.ssh/authorized_keys", "ssh_keys"), ("/root/.ssh/authorized_keys2", "ssh_keys"),
    ("/home/*/.ssh/authorized_keys", "ssh_keys"), ("/home/*/.ssh/authorized_keys2", "ssh_keys"),
    ("/etc/crontab", "cron"), ("/etc/cron.d/*", "cron"), ("/etc/cron.hourly/*", "cron"), ("/etc/cron.daily/*", "cron"),
    ("/etc/cron.weekly/*", "cron"), ("/etc/cron.monthly/*", "cron"), ("/var/spool/cron/crontabs/*", "cron"),
    ("/etc/systemd/system/*", "systemd"), ("/etc/systemd/system/*/*", "systemd"),
    ("/etc/rc.local", "startup"), ("/etc/profile", "startup"), ("/etc/profile.d/*", "startup"),
    ("/etc/bash.bashrc", "startup"), ("/etc/environment", "startup"), ("/root/.bashrc", "startup"),
    ("/root/.profile", "startup"), ("/etc/update-motd.d/*", "startup"),
    ("/etc/ld.so.preload", "loader"), ("/etc/ld.so.conf", "loader"), ("/etc/ld.so.conf.d/*", "loader"),
    ("/etc/pam.d/*", "pam"), ("/etc/security/access.conf", "pam"), ("/etc/security/limits.conf", "pam"),
    ("/etc/nsswitch.conf", "network"), ("/etc/hosts", "network"), ("/etc/hosts.allow", "network"),
    ("/etc/hosts.deny", "network"),
    ("/etc/iptables/rules.v4", "firewall"), ("/etc/iptables/rules.v6", "firewall"), ("/etc/nftables.conf", "firewall"),
    ("/etc/ufw/user.rules", "firewall"), ("/etc/ufw/user6.rules", "firewall"), ("/etc/ufw/before.rules", "firewall"),
    ("/etc/ufw/before6.rules", "firewall"), ("/etc/default/ufw", "firewall"),
    ("/etc/antodon/*", "antodon"),
];

/// Files whose content is a secret: hashed only.
fn secret(p: &str) -> bool {
    p == "/etc/shadow" || p == "/etc/gshadow" || p == "/etc/antodon/cli.token" || p == "/etc/antodon/antodon.conf"
        || p.ends_with("_key") || p.contains("/private")
}

/// Per-user line hashes instead of content (the user is the first field).
fn per_user(p: &str) -> bool {
    p == "/etc/shadow" || p == "/etc/gshadow"
}

/// The paths a pattern names that exist (a missing literal path is listed as missing).
pub fn expand(pattern: &str) -> Vec<PathBuf> {
    if !pattern.contains('*') {
        return vec![PathBuf::from(pattern)];
    }
    let mut out = vec![PathBuf::from("/")];
    for comp in pattern.trim_start_matches('/').split('/') {
        let mut next = vec![];
        for base in &out {
            if comp.contains('*') {
                let (pre, post) = comp.split_once('*').unwrap();
                if let Ok(rd) = std::fs::read_dir(base) {
                    let mut names: Vec<String> =
                        rd.filter_map(|e| e.ok()).map(|e| e.file_name().to_string_lossy().into_owned()).collect();
                    names.sort();
                    for n in names {
                        if n.len() >= pre.len() + post.len() && n.starts_with(pre) && n.ends_with(post) && !n.starts_with('.') {
                            next.push(base.join(&n));
                        }
                    }
                }
            } else {
                next.push(base.join(comp));
            }
        }
        out = next;
    }
    out.into_iter().filter(|p| p.symlink_metadata().is_ok()).collect()
}

pub fn file_states() -> Value {
    let mut files = Map::new();
    let mut truncated = false;
    for (pattern, kind) in WATCHED {
        for p in expand(pattern) {
            if files.len() >= MAX_FILES {
                truncated = true;
                break;
            }
            let key = p.to_string_lossy().into_owned();
            if files.contains_key(&key) {
                continue;
            }
            files.insert(key.clone(), state(&p, kind));
        }
    }
    json!({"files": files, "truncated": truncated, "watched": WATCHED.iter().map(|(p, _)| *p).collect::<Vec<_>>()})
}

fn state(p: &Path, kind: &str) -> Value {
    let key = p.to_string_lossy();
    let md = match p.symlink_metadata() {
        Ok(m) => m,
        Err(_) => return json!({"kind": kind, "exists": false}),
    };
    let mut v = json!({"kind": kind, "exists": true, "mode": format!("{:o}", md.permissions().mode() & 0o7777),
                       "uid": md.uid(), "gid": md.gid(), "size": md.len(), "mtime": md.mtime()});
    if md.file_type().is_symlink() {
        v["symlink"] = json!(std::fs::read_link(p).map(|t| t.to_string_lossy().into_owned()).unwrap_or_default());
        return v;
    }
    if md.is_dir() {
        v["dir"] = json!(true);
        return v;
    }
    if !md.is_file() || md.len() > MAX_HASHED {
        v["unhashed"] = json!(true);
        return v;
    }
    match std::fs::read(p) {
        Ok(data) => {
            v["sha256"] = json!(hex(&sha256(&data)));
            if per_user(&key) {
                v["users"] = Value::Object(users(&data));
            } else if !secret(&key) && md.len() <= MAX_CONTENT {
                v["content"] = json!(String::from_utf8_lossy(&data));
            }
        }
        Err(e) => v["error"] = json!(e.to_string()),
    }
    v
}

/// user → SHA-256 of the user's line (shadow, gshadow).
fn users(data: &[u8]) -> Map<String, Value> {
    String::from_utf8_lossy(data)
        .lines()
        .filter_map(|l| l.split_once(':').map(|(u, _)| (u.to_string(), json!(hex(&sha256(l.as_bytes()))))))
        .collect()
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{:02x}", x)).collect()
}

// -- SHA-256 (FIPS 180-4), no dependency ---------------------------------------------

const K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98,
    0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8,
    0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819,
    0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
    0xc67178f2,
];

pub fn sha256(data: &[u8]) -> [u8; 32] {
    let mut h: [u32; 8] =
        [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
    let mut msg = data.to_vec();
    let bits = (data.len() as u64).wrapping_mul(8);
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bits.to_be_bytes());
    for chunk in msg.chunks(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([chunk[4 * i], chunk[4 * i + 1], chunk[4 * i + 2], chunk[4 * i + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let (mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]);
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ (!e & g);
            let t1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (x, y) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *x = x.wrapping_add(y);
        }
    }
    let mut out = [0u8; 32];
    for (i, x) in h.iter().enumerate() {
        out[4 * i..4 * i + 4].copy_from_slice(&x.to_be_bytes());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_vectors() {
        assert_eq!(hex(&sha256(b"")), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
        assert_eq!(hex(&sha256(b"abc")), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        assert_eq!(hex(&sha256(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")),
                   "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1");
        assert_eq!(hex(&sha256(&vec![b'a'; 1_000_000])),
                   "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0");
    }

    #[test]
    fn states_and_patterns() {
        let d = std::env::temp_dir().join(format!("antodon-files-{}", std::process::id()));
        std::fs::create_dir_all(d.join("home/alice/.ssh")).unwrap();
        std::fs::create_dir_all(d.join("home/bob/.ssh")).unwrap();
        std::fs::create_dir_all(d.join("home/.hidden/.ssh")).unwrap();
        std::fs::write(d.join("home/alice/.ssh/authorized_keys"), "ssh-ed25519 AAAA alice\n").unwrap();
        std::fs::write(d.join("home/.hidden/.ssh/authorized_keys"), "x\n").unwrap();
        let pat = format!("{}/home/*/.ssh/authorized_keys", d.display());
        let found = expand(&pat);
        assert_eq!(found, vec![d.join("home/alice/.ssh/authorized_keys")], "bob has none, dot directories are not users");
        // a literal path that does not exist is listed (as missing)
        assert_eq!(expand("/nonexistent/antodon"), vec![PathBuf::from("/nonexistent/antodon")]);
        let s = state(&found[0], "ssh_keys");
        assert_eq!(s["content"], "ssh-ed25519 AAAA alice\n");
        assert_eq!(s["sha256"], hex(&sha256(b"ssh-ed25519 AAAA alice\n")));
        assert_eq!(state(Path::new("/nonexistent/antodon"), "x")["exists"], false);
        // the shadow form: per-user hashes of the lines, never the hashes themselves
        let u = users(b"root:$6$secret:19000:0:99999:7:::\nalice:!:19000::::::\n");
        assert_eq!(u.len(), 2);
        assert_eq!(u["root"], hex(&sha256(b"root:$6$secret:19000:0:99999:7:::")));
        assert!(!u["root"].to_string().contains("secret"));
        assert!(per_user("/etc/shadow") && secret("/etc/shadow") && secret("/etc/antodon/cli.token") && !secret("/etc/passwd"));
        std::os::unix::fs::symlink("/etc/hostname", d.join("link")).unwrap();
        assert_eq!(state(&d.join("link"), "x")["symlink"], "/etc/hostname");
        std::fs::remove_dir_all(&d).ok();
    }
}
