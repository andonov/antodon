// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// Read-only views of the host's network for the firewall audit (the node's
// netaudit): nothing here changes anything. Fixed programs with fixed
// arguments, nothing from the request reaches a command line, and every
// output is capped.
//
//   net_snapshot     the whole nftables ruleset (nft -j), the iptables-nft
//                    rules as iptables-save prints them (IPv4 and IPv6),
//                    routes and policy rules (IPv4 and IPv6), addresses,
//                    links, and the kernel's network settings that matter
//   docker_snapshot  Docker's containers (each inspected), networks and
//                    version, by GETs on its socket, when Docker runs
//
// Legacy (non-nft) iptables needs raw IPv4 sockets, which this helper may not
// open (its unit allows Unix and netlink only): its rules are reported as not
// read. Ubuntu 22.04 and later use the nft backend.

use serde_json::{json, Map, Value};
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::Command;
use std::time::Duration;

const MAX_OUTPUT: usize = 4 * 1024 * 1024;
const MAX_CONTAINERS: usize = 200;

/// The first of these paths that exists.
fn find(paths: &[&str]) -> Option<String> {
    paths.iter().find(|p| Path::new(p).exists()).map(|p| p.to_string())
}

/// Run a fixed program; its stdout as text, or why not.
fn run(paths: &[&str], args: &[&str]) -> Result<String, String> {
    let prog = find(paths).ok_or_else(|| format!("not installed: {}", paths[0]))?;
    let out = Command::new(&prog).args(args).output().map_err(|e| format!("{}: {}", prog, e))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        return Err(format!("{} {}: {}", prog, args.join(" "), err.trim()));
    }
    let mut s = String::from_utf8_lossy(&out.stdout).into_owned();
    if s.len() > MAX_OUTPUT {
        s.truncate(MAX_OUTPUT);
    }
    Ok(s)
}

/// A program's JSON output, or {"error": why}.
fn run_json(paths: &[&str], args: &[&str]) -> Value {
    match run(paths, args) {
        Ok(s) if s.trim().is_empty() => json!([]),
        Ok(s) => serde_json::from_str(&s).unwrap_or_else(|e| json!({"error": format!("not JSON: {}", e)})),
        Err(e) => json!({"error": e}),
    }
}

fn run_text(paths: &[&str], args: &[&str]) -> Value {
    match run(paths, args) {
        Ok(s) => json!(s),
        Err(e) => json!({"error": e}),
    }
}

const NFT: &[&str] = &["/usr/sbin/nft", "/sbin/nft"];
const IP: &[&str] = &["/usr/sbin/ip", "/usr/bin/ip", "/sbin/ip", "/bin/ip"];
const IPT_SAVE: &[&str] = &["/usr/sbin/iptables-nft-save", "/sbin/iptables-nft-save"];
const IP6T_SAVE: &[&str] = &["/usr/sbin/ip6tables-nft-save", "/sbin/ip6tables-nft-save"];

/// The kernel settings the audit reads (net.*), as /proc/sys paths.
pub const SYSCTLS: &[&str] = &[
    "net/ipv4/ip_forward",
    "net/ipv6/conf/all/forwarding",
    "net/ipv4/conf/all/rp_filter",
    "net/ipv4/conf/default/rp_filter",
    "net/ipv4/conf/all/accept_redirects",
    "net/ipv4/conf/all/send_redirects",
    "net/ipv4/conf/all/accept_source_route",
    "net/ipv6/conf/all/accept_redirects",
    "net/ipv6/conf/all/accept_source_route",
    "net/ipv4/conf/all/route_localnet",
    "net/bridge/bridge-nf-call-iptables",
    "net/bridge/bridge-nf-call-ip6tables",
];

fn sysctls(root: &str) -> Value {
    let mut m = Map::new();
    for k in SYSCTLS {
        let v = std::fs::read_to_string(format!("{}/{}", root, k))
            .map(|s| json!(s.trim()))
            .unwrap_or(Value::Null);
        m.insert(k.replace('/', "."), v);
    }
    Value::Object(m)
}

/// The legacy (x_tables) tables loaded in the kernel, from a /proc/net/*_names
/// file; it exists only while the legacy module is loaded: None.
fn legacy_tables(path: &str) -> Option<Vec<String>> {
    std::fs::read_to_string(path)
        .ok()
        .map(|s| s.lines().map(str::trim).filter(|l| !l.is_empty()).map(String::from).collect())
}

pub fn net_snapshot() -> Value {
    let legacy = find(&["/usr/sbin/iptables-legacy-save", "/sbin/iptables-legacy-save"]).is_some();
    json!({
        "nft": run_json(NFT, &["-j", "list", "ruleset"]),
        "iptables": {"v4": run_text(IPT_SAVE, &[]), "v6": run_text(IP6T_SAVE, &[])},
        // legacy rules cannot be read here (raw sockets), but which legacy
        // tables are loaded can: none loaded, no legacy rules
        "iptables_legacy": {"installed": legacy,
                            "tables_v4": legacy_tables("/proc/net/ip_tables_names"),
                            "tables_v6": legacy_tables("/proc/net/ip6_tables_names")},
        "routes": {"v4": run_json(IP, &["-j", "-4", "route", "show", "table", "all"]),
                   "v6": run_json(IP, &["-j", "-6", "route", "show", "table", "all"])},
        "rules": {"v4": run_json(IP, &["-j", "-4", "rule", "show"]),
                  "v6": run_json(IP, &["-j", "-6", "rule", "show"])},
        "addresses": run_json(IP, &["-j", "address", "show"]),
        "links": run_json(IP, &["-j", "link", "show"]),
        "sysctl": sysctls("/proc/sys"),
    })
}

// -- Docker ------------------------------------------------------------------

const DOCKER_SOCKETS: &[&str] = &["/run/docker.sock", "/var/run/docker.sock"];

/// A container id as Docker gives it: hex, 12 to 64 characters.
pub fn valid_id(id: &str) -> bool {
    (12..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_hexdigit())
}

/// GET a fixed path on Docker's socket (HTTP/1.0: no chunked bodies); the
/// body as JSON.
fn docker_get(sock: &str, path: &str) -> Result<Value, String> {
    let mut s = UnixStream::connect(sock).map_err(|e| format!("{}: {}", sock, e))?;
    s.set_read_timeout(Some(Duration::from_secs(10))).ok();
    s.set_write_timeout(Some(Duration::from_secs(5))).ok();
    write!(s, "GET {} HTTP/1.0\r\nHost: docker\r\n\r\n", path).map_err(|e| e.to_string())?;
    let mut buf = Vec::new();
    s.take(MAX_OUTPUT as u64).read_to_end(&mut buf).map_err(|e| e.to_string())?;
    parse_http(&buf)
}

/// An HTTP/1.0 response: 200 and a JSON body, else why not.
pub fn parse_http(buf: &[u8]) -> Result<Value, String> {
    let text = String::from_utf8_lossy(buf);
    let (head, body) = text.split_once("\r\n\r\n").ok_or("no HTTP header")?;
    let status = head.lines().next().unwrap_or("");
    if status.split_whitespace().nth(1) != Some("200") {
        return Err(format!("docker answered {}", status));
    }
    serde_json::from_str(body).map_err(|e| format!("not JSON: {}", e))
}

pub fn docker_snapshot() -> Value {
    let sock = match find(DOCKER_SOCKETS) {
        Some(s) => s,
        None => return json!({"available": false, "reason": "no Docker socket"}),
    };
    let containers = match docker_get(&sock, "/containers/json?all=1") {
        Ok(Value::Array(cs)) => cs,
        Ok(_) => return json!({"available": false, "reason": "unexpected answer to /containers/json"}),
        Err(e) => return json!({"available": false, "reason": e}),
    };
    let mut inspected = Vec::new();
    for c in containers.iter().take(MAX_CONTAINERS) {
        match c.get("Id").and_then(Value::as_str) {
            Some(id) if valid_id(id) => match docker_get(&sock, &format!("/containers/{}/json", id)) {
                Ok(v) => inspected.push(v),
                Err(e) => inspected.push(json!({"Id": id, "error": e})),
            },
            _ => {}
        }
    }
    json!({
        "available": true,
        "version": docker_get(&sock, "/version").unwrap_or_else(|e| json!({"error": e})),
        "containers": inspected,
        "truncated": containers.len() > MAX_CONTAINERS,
        "networks": docker_get(&sock, "/networks").unwrap_or_else(|e| json!({"error": e})),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn container_ids() {
        assert!(valid_id("0123456789ab"));
        assert!(valid_id(&"a".repeat(64)));
        assert!(!valid_id("0123456789a"));
        assert!(!valid_id(&"a".repeat(65)));
        assert!(!valid_id("../../etc/passwd0"));
        assert!(!valid_id("0123456789ab/x"));
    }

    #[test]
    fn http_answers() {
        let ok = b"HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n[{\"Id\":\"abc\"}]";
        assert_eq!(parse_http(ok).unwrap(), json!([{"Id": "abc"}]));
        assert!(parse_http(b"HTTP/1.0 404 Not Found\r\n\r\n{}").unwrap_err().contains("404"));
        assert!(parse_http(b"garbage").is_err());
        assert!(parse_http(b"HTTP/1.0 200 OK\r\n\r\nnot json").unwrap_err().contains("not JSON"));
    }

    #[test]
    fn sysctls_read_what_exists() {
        let dir = std::env::temp_dir().join(format!("antodon-sysctl-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("net/ipv4")).unwrap();
        std::fs::write(dir.join("net/ipv4/ip_forward"), "1\n").unwrap();
        let v = sysctls(dir.to_str().unwrap());
        assert_eq!(v["net.ipv4.ip_forward"], json!("1"));
        assert_eq!(v["net.ipv6.conf.all.forwarding"], Value::Null);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn legacy_table_names() {
        let f = std::env::temp_dir().join(format!("antodon-iptn-{}", std::process::id()));
        std::fs::write(&f, "nat\nfilter\n").unwrap();
        assert_eq!(legacy_tables(f.to_str().unwrap()), Some(vec!["nat".to_string(), "filter".to_string()]));
        std::fs::remove_file(&f).ok();
        assert_eq!(legacy_tables("/nonexistent/ip_tables_names"), None);
    }

    #[test]
    fn missing_programs_say_so() {
        assert!(run(&["/nonexistent/antodon-x"], &[]).unwrap_err().contains("not installed"));
        assert_eq!(run_json(&["/nonexistent/antodon-x"], &[])["error"].as_str().map(|s| s.contains("not installed")), Some(true));
    }
}
