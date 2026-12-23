// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// /etc/antodon/helper.toml: owned by root, read only by the helper. Every
// field has a default; unknown fields are refused so a typo is not silently
// ignored.

use serde::Deserialize;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct Config {
    /// The socket Antodon's node talks to.
    pub socket: PathBuf,
    /// Who may connect (the node's user), by uid; root may always.
    pub allowed_uid: u32,
    /// The same by name (the package's way: the uid differs per machine),
    /// looked up in /etc/passwd at start; it wins over allowed_uid.
    pub allowed_user: Option<String>,
    /// Group given to the socket (mode 0660); empty: left as it is.
    pub socket_group: Option<String>,
    /// Addresses and ranges never blocked (the owner's own networks).
    pub never_block: Vec<String>,
    /// More of them, one per line (# comments), as `antodon setup` writes
    /// them; a missing file is no entries.
    pub never_block_file: PathBuf,
    /// SSH ports whose live sessions are never cut (listening sshd ports
    /// found in /proc are added).
    pub ssh_ports: Vec<u16>,
    /// OpenVPN status files: their connected clients' real addresses are
    /// never blocked either (a block would cut them off the whole VPN).
    pub vpn_status_files: Vec<PathBuf>,
    pub max_active_blocks: usize,
    pub max_ttl_s: u64,
    pub max_blocks_per_minute: usize,
    /// Active blocks, kept to restore them at boot.
    pub state_file: PathBuf,
    /// Port knocking (knock.rs): the UDP port a peer's signed knock comes
    /// to; none: off.
    pub knock_port: Option<u16>,
    /// The NFLOG group the kernel copies knocks to.
    pub knock_nflog_group: u16,
    /// The longest a knock opens SSH for.
    pub knock_max_ttl_s: u64,
    /// New SSH connections only from never_block and addresses a knock
    /// opened (firewall.rs); needs never_block, so the owner keeps a way in.
    pub ssh_gate: bool,
    /// nft, or "dry-run:<file>" to record the commands instead (tests).
    pub backend: String,
    pub nft: PathBuf,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            socket: PathBuf::from("/run/antodon/helper.sock"),
            allowed_uid: 0,
            allowed_user: None,
            socket_group: Some("_antodon".into()),
            never_block: vec![],
            never_block_file: PathBuf::from("/etc/antodon/never-block.list"),
            ssh_ports: vec![22],
            vpn_status_files: vec![PathBuf::from("/etc/openvpn/server/openvpn-status.log"),
                                   PathBuf::from("/run/openvpn-server/status-server.log"),
                                   PathBuf::from("/var/log/openvpn/openvpn-status.log"),
                                   PathBuf::from("/var/log/openvpn/status.log")],
            max_active_blocks: 10_000,
            max_ttl_s: 30 * 86_400,
            max_blocks_per_minute: 60,
            state_file: PathBuf::from("/var/lib/antodon-helper/blocks.json"),
            knock_port: None,
            knock_nflog_group: 7419,
            knock_max_ttl_s: 300,
            ssh_gate: false,
            backend: "nft".into(),
            nft: PathBuf::from("/usr/sbin/nft"),
        }
    }
}

impl Config {
    pub fn load(path: &Path) -> Result<Config, String> {
        let mut cfg: Config = match std::fs::read_to_string(path) {
            Ok(text) => toml::from_str(&text).map_err(|e| format!("{}: {}", path.display(), e))?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Config::default(),
            Err(e) => return Err(format!("{}: {}", path.display(), e)),
        };
        let file = cfg.never_block_file.clone();
        cfg.never_block.extend(never_block_list(&file)?);
        if cfg.ssh_gate && cfg.never_block.is_empty() {
            return Err(format!("{}: ssh_gate needs never_block (the addresses you always reach SSH from): \
                                without it a gate could shut you out", path.display()));
        }
        if cfg.knock_port == Some(0) || !(10..=3600).contains(&cfg.knock_max_ttl_s) {
            return Err(format!("{}: knock_port 1-65535, knock_max_ttl_s 10-3600", path.display()));
        }
        if let Some(name) = cfg.allowed_user.clone() {
            cfg.allowed_uid = uid_of(&name, Path::new("/etc/passwd"))?;
        }
        Ok(cfg)
    }
}

/// A user's uid from a passwd file (system users the package creates live
/// there); an unknown name is an error, never "anyone".
pub fn uid_of(name: &str, passwd: &Path) -> Result<u32, String> {
    let text = std::fs::read_to_string(passwd).map_err(|e| format!("{}: {}", passwd.display(), e))?;
    text.lines()
        .filter_map(|l| {
            let mut f = l.split(':');
            match (f.next(), f.next(), f.next()) {
                (Some(n), Some(_), Some(uid)) if n == name => uid.parse::<u32>().ok(),
                _ => None,
            }
        })
        .next()
        .ok_or_else(|| format!("allowed_user {}: no such user in {}", name, passwd.display()))
}

/// The never-block list file: one address or range per line; blank lines
/// and # comments are ignored. Each entry is checked with the others when
/// the helper starts.
pub fn never_block_list(path: &Path) -> Result<Vec<String>, String> {
    match std::fs::read_to_string(path) {
        Ok(text) => Ok(text
            .lines()
            .map(|l| l.split('#').next().unwrap_or("").trim())
            .filter(|l| !l.is_empty())
            .map(String::from)
            .collect()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(vec![]),
        Err(e) => Err(format!("{}: {}", path.display(), e)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("antodon-cfg-{}-{}", std::process::id(), name));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn list_file_adds_entries() {
        let d = tmp("list");
        let list = d.join("never-block.list");
        std::fs::write(&list, "# the office\n198.51.100.0/24\n\n  203.0.113.7  # my laptop\n").unwrap();
        let toml = d.join("helper.toml");
        std::fs::write(&toml, format!("never_block = [\"10.0.0.0/8\"]\nnever_block_file = \"{}\"\n", list.display())).unwrap();
        let cfg = Config::load(&toml).unwrap();
        assert_eq!(cfg.never_block, vec!["10.0.0.0/8", "198.51.100.0/24", "203.0.113.7"]);
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn user_by_name() {
        let d = tmp("passwd");
        let p = d.join("passwd");
        std::fs::write(&p, "root:x:0:0:root:/root:/bin/bash\nantodon:x:998:998::/var/lib/antodon:/usr/sbin/nologin\n").unwrap();
        assert_eq!(uid_of("antodon", &p), Ok(998));
        assert_eq!(uid_of("root", &p), Ok(0));
        assert!(uid_of("nobody-here", &p).is_err());
        assert!(uid_of("antodo", &p).is_err());
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn gate_needs_never_block() {
        let d = tmp("gate");
        let toml = d.join("helper.toml");
        std::fs::write(&toml, format!("never_block_file = \"{}/none.list\"\nknock_port = 62201\nssh_gate = true\n", d.display())).unwrap();
        assert!(Config::load(&toml).unwrap_err().contains("ssh_gate needs never_block"));
        std::fs::write(&toml, format!("never_block_file = \"{}/none.list\"\nnever_block = [\"10.20.0.0/16\"]\nknock_port = 62201\nssh_gate = true\n", d.display())).unwrap();
        let c = Config::load(&toml).unwrap();
        assert_eq!((c.knock_port, c.ssh_gate, c.knock_nflog_group, c.knock_max_ttl_s), (Some(62201), true, 7419, 300));
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn missing_list_is_empty() {
        let d = tmp("missing");
        let toml = d.join("helper.toml");
        std::fs::write(&toml, format!("never_block_file = \"{}/none.list\"\n", d.display())).unwrap();
        assert!(Config::load(&toml).unwrap().never_block.is_empty());
        std::fs::remove_dir_all(&d).unwrap();
    }
}
