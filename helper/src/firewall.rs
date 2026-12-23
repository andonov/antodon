// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// The firewall: a table of Antodon's own, never the owner's rules.
//
//   table inet antodon
//     set in4 / in6    { type ipv4_addr / ipv6_addr; flags timeout }   sources
//     set out4 / out6  { ... }                                          destinations
//     set in4net / in6net { ...; flags interval, timeout }               source ranges
//                      (a /24 or /48 at most: a network attacking together)
//     chain input  { type filter hook input  priority -10; ip saddr @in4 drop; ip6 saddr @in6 drop }
//     chain output { type filter hook output priority -10; ip daddr @out4 drop; ip6 daddr @out6 drop }
//
// With port knocking (config knock_port, knock.rs), also:
//
//     set knock4 / knock6 { ...; flags timeout }   sources a peer's signed knock opened SSH for
//     input: udp dport <knock_port> limit 50/s log group <nflog_group>
//              (a copy to the helper; ufw still drops the packet: the port stays closed)
//   and with ssh_gate, after the block drops (a block still wins):
//     input: tcp dport {ssh ports} ip saddr @knock4 accept   (and ip6 @knock6)
//            tcp dport {ssh ports} ip saddr {never_block} accept
//            iifname "lo" accept
//            tcp dport {ssh ports} ct state new drop
//   An accept here only ends this chain: ufw's rules still apply after it.
//   Live sessions are never cut (only new connections are dropped).
//
// Priority -10 runs before ufw's chains, and a drop is final across tables.
// Every element carries a timeout: the kernel removes it when it expires,
// even if Antodon and this helper are stopped. Commands go to nft as JSON
// (nft -j -f -); the dry-run backend writes the same JSON to a file.

use crate::net::Cidr;
use crate::protocol::Direction;
use serde_json::{json, Value};
use std::io::Write;
use std::net::IpAddr;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::Mutex;

pub const TABLE: &str = "antodon";

pub trait Backend: Send + Sync {
    fn apply(&self, commands: Vec<Value>) -> Result<(), String>;
    fn table_present(&self) -> bool;
}

pub fn set_name(ip: &IpAddr, dir: Direction) -> &'static str {
    match (ip.is_ipv4(), dir) {
        (true, Direction::Out) => "out4",
        (false, Direction::Out) => "out6",
        (true, _) => "in4",
        (false, _) => "in6",
    }
}

/// What the table holds beyond the blocks.
#[derive(Debug, Clone, Default)]
pub struct Layout {
    /// Port knocking: (knock UDP port, NFLOG group).
    pub knock: Option<(u16, u16)>,
    /// The SSH gate: SSH ports, and the never_block ranges always let in.
    pub gate: Option<Gate>,
}

#[derive(Debug, Clone)]
pub struct Gate {
    pub ssh_ports: Vec<u16>,
    pub never: Vec<Cidr>,
}

fn rule(expr: Vec<Value>) -> Value {
    json!({"add": {"rule": {"family": "inet", "table": TABLE, "chain": "input", "expr": expr}}})
}

fn mtch(left: Value, right: Value) -> Value {
    json!({"match": {"op": "==", "left": left, "right": right}})
}

fn prefix(c: &Cidr) -> Value {
    let net = c.network();
    if (net.is_ipv4() && c.prefix == 32) || (net.is_ipv6() && c.prefix == 128) {
        json!(net.to_string())
    } else {
        json!({"prefix": {"addr": net.to_string(), "len": c.prefix}})
    }
}

/// Create the table, its sets and chains, idempotently (rules are flushed
/// and added again, so running it twice gives the same table).
pub fn ensure_commands(layout: &Layout) -> Vec<Value> {
    let mut c = vec![json!({"add": {"table": {"family": "inet", "name": TABLE}}})];
    let mut sets = vec![("in4", "ipv4_addr"), ("in6", "ipv6_addr"), ("out4", "ipv4_addr"), ("out6", "ipv6_addr")];
    if layout.knock.is_some() {
        sets.extend([("knock4", "ipv4_addr"), ("knock6", "ipv6_addr")]);
    }
    for (name, ty) in sets {
        c.push(json!({"add": {"set": {"family": "inet", "table": TABLE, "name": name, "type": ty, "flags": ["timeout"]}}}));
    }
    for (name, ty) in [("in4net", "ipv4_addr"), ("in6net", "ipv6_addr")] {
        c.push(json!({"add": {"set": {"family": "inet", "table": TABLE, "name": name, "type": ty, "flags": ["interval", "timeout"]}}}));
    }
    for (chain, hook) in [("input", "input"), ("output", "output")] {
        c.push(json!({"add": {"chain": {"family": "inet", "table": TABLE, "name": chain, "type": "filter",
                                         "hook": hook, "prio": -10, "policy": "accept"}}}));
        c.push(json!({"flush": {"chain": {"family": "inet", "table": TABLE, "name": chain}}}));
    }
    for (chain, proto, field, set) in [("input", "ip", "saddr", "in4"), ("input", "ip6", "saddr", "in6"),
                                       ("input", "ip", "saddr", "in4net"), ("input", "ip6", "saddr", "in6net"),
                                       ("output", "ip", "daddr", "out4"), ("output", "ip6", "daddr", "out6")] {
        c.push(json!({"add": {"rule": {"family": "inet", "table": TABLE, "chain": chain, "expr": [
            {"match": {"op": "==", "left": {"payload": {"protocol": proto, "field": field}}, "right": format!("@{}", set)}},
            {"drop": null}]}}}));
    }
    if let Some((port, group)) = layout.knock {
        c.push(rule(vec![mtch(json!({"payload": {"protocol": "udp", "field": "dport"}}), json!(port)),
                         json!({"limit": {"rate": 50, "per": "second"}}),
                         json!({"log": {"group": group}})]));
    }
    if let Some(g) = &layout.gate {
        let ssh = json!({"set": g.ssh_ports});
        let dport = || mtch(json!({"payload": {"protocol": "tcp", "field": "dport"}}), ssh.clone());
        if layout.knock.is_some() {
            for (proto, set) in [("ip", "@knock4"), ("ip6", "@knock6")] {
                c.push(rule(vec![dport(), mtch(json!({"payload": {"protocol": proto, "field": "saddr"}}), json!(set)),
                                 json!({"accept": null})]));
            }
        }
        for (proto, v4) in [("ip", true), ("ip6", false)] {
            let nets: Vec<Value> = g.never.iter().filter(|n| n.addr.is_ipv4() == v4).map(prefix).collect();
            if !nets.is_empty() {
                c.push(rule(vec![dport(), mtch(json!({"payload": {"protocol": proto, "field": "saddr"}}), json!({"set": nets})),
                                 json!({"accept": null})]));
            }
        }
        c.push(rule(vec![mtch(json!({"meta": {"key": "iifname"}}), json!("lo")), json!({"accept": null})]));
        c.push(rule(vec![dport(), json!({"match": {"op": "in", "left": {"ct": {"key": "state"}}, "right": "new"}}),
                         json!({"drop": null})]));
    }
    c
}

/// Let a knocking peer's address reach SSH for ttl_s seconds.
pub fn allow_command(ip: &IpAddr, ttl_s: u64) -> Value {
    let set = if ip.is_ipv4() { "knock4" } else { "knock6" };
    json!({"add": {"element": {"family": "inet", "table": TABLE, "name": set,
                               "elem": [{"elem": {"val": ip.to_string(), "timeout": ttl_s}}]}}})
}

pub fn add_command(ip: &IpAddr, dir: Direction, ttl_s: u64) -> Value {
    json!({"add": {"element": {"family": "inet", "table": TABLE, "name": set_name(ip, dir),
                               "elem": [{"elem": {"val": ip.to_string(), "timeout": ttl_s}}]}}})
}

pub fn delete_command(ip: &IpAddr, dir: Direction) -> Value {
    json!({"delete": {"element": {"family": "inet", "table": TABLE, "name": set_name(ip, dir), "elem": [ip.to_string()]}}})
}

/// A source range (inbound only): its set and the element as nft writes it.
fn net_elem(c: &Cidr) -> (&'static str, Value) {
    let set = if c.addr.is_ipv4() { "in4net" } else { "in6net" };
    (set, json!({"prefix": {"addr": c.network().to_string(), "len": c.prefix}}))
}

pub fn add_net_command(c: &Cidr, ttl_s: u64) -> Value {
    let (set, val) = net_elem(c);
    json!({"add": {"element": {"family": "inet", "table": TABLE, "name": set, "elem": [{"elem": {"val": val, "timeout": ttl_s}}]}}})
}

pub fn delete_net_command(c: &Cidr) -> Value {
    let (set, val) = net_elem(c);
    json!({"delete": {"element": {"family": "inet", "table": TABLE, "name": set, "elem": [val]}}})
}

pub fn flush_commands() -> Vec<Value> {
    vec![json!({"delete": {"table": {"family": "inet", "name": TABLE}}})]
}

/// The real thing: nft with a JSON script on stdin.
pub struct Nft {
    pub path: PathBuf,
}

impl Backend for Nft {
    fn apply(&self, commands: Vec<Value>) -> Result<(), String> {
        let script = json!({"nftables": commands}).to_string();
        let mut child = Command::new(&self.path)
            .args(["-j", "-f", "-"])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("cannot run {}: {}", self.path.display(), e))?;
        child.stdin.take().unwrap().write_all(script.as_bytes()).map_err(|e| e.to_string())?;
        let out = child.wait_with_output().map_err(|e| e.to_string())?;
        if out.status.success() {
            Ok(())
        } else {
            Err(String::from_utf8_lossy(&out.stderr).trim().to_string())
        }
    }

    fn table_present(&self) -> bool {
        Command::new(&self.path)
            .args(["-j", "list", "table", "inet", TABLE])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    }
}

/// Records each script (one JSON line) instead of running it.
pub struct DryRun {
    pub file: PathBuf,
    pub present: Mutex<bool>,
}

impl Backend for DryRun {
    fn apply(&self, commands: Vec<Value>) -> Result<(), String> {
        let line = json!({"nftables": commands}).to_string();
        let mut f = std::fs::OpenOptions::new().create(true).append(true).open(&self.file).map_err(|e| e.to_string())?;
        writeln!(f, "{}", line).map_err(|e| e.to_string())?;
        let mut p = self.present.lock().unwrap();
        if line.contains(r#""delete":{"table""#) {
            *p = false;
        } else if line.contains(r#""add":{"table""#) {
            *p = true;
        }
        Ok(())
    }

    fn table_present(&self) -> bool {
        *self.present.lock().unwrap()
    }
}

pub fn backend(spec: &str, nft: PathBuf) -> Box<dyn Backend> {
    match spec.strip_prefix("dry-run:") {
        Some(file) => Box::new(DryRun { file: PathBuf::from(file), present: Mutex::new(false) }),
        None => Box::new(Nft { path: nft }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn commands() {
        let ip4: IpAddr = "203.0.113.9".parse().unwrap();
        let ip6: IpAddr = "2001:db8::5".parse().unwrap();
        assert_eq!(set_name(&ip4, Direction::In), "in4");
        assert_eq!(set_name(&ip6, Direction::Out), "out6");
        let add = add_command(&ip4, Direction::In, 3600).to_string();
        assert!(add.contains(r#""name":"in4""#) && add.contains(r#""timeout":3600"#) && add.contains("203.0.113.9"));
        let ensure = json!({"nftables": ensure_commands(&Layout::default())}).to_string();
        assert!(ensure.contains(r#""prio":-10"#) && ensure.contains(r#""right":"@out6""#) && ensure.contains(r#""flags":["timeout"]"#));
        assert_eq!(ensure.matches(r#""drop":null"#).count(), 6);
        assert!(!ensure.contains("knock"));
        assert!(ensure.contains(r#""name":"in4net""#) && ensure.contains(r#""flags":["interval","timeout"]"#));
        let net = Cidr::parse("203.0.113.77/24").unwrap();
        let a = add_net_command(&net, 3600).to_string();
        assert!(a.contains(r#""name":"in4net""#) && a.contains(r#"{"prefix":{"addr":"203.0.113.0","len":24}}"#) && a.contains(r#""timeout":3600"#));
        assert!(delete_net_command(&Cidr::parse("2001:db8:7::/48").unwrap()).to_string().contains(r#""name":"in6net""#));
    }

    #[test]
    fn knock_and_gate() {
        let never = vec![Cidr::parse("10.20.1.2/16").unwrap(), Cidr::parse("2001:db8::/32").unwrap(), Cidr::parse("192.0.2.7").unwrap()];
        let knock = Layout { knock: Some((62201, 7419)), gate: None };
        let k = json!({"nftables": ensure_commands(&knock)}).to_string();
        assert!(k.contains(r#""name":"knock4""#) && k.contains(r#""log":{"group":7419}"#) && k.contains(r#""right":62201"#));
        assert!(!k.contains(r#""ct""#), "no gate without ssh_gate");
        let gated = Layout { knock: Some((62201, 7419)), gate: Some(Gate { ssh_ports: vec![22, 2222], never }) };
        let g = json!({"nftables": ensure_commands(&gated)}).to_string();
        // the knock set and never_block (host bits cleared) let in; then new SSH connections drop
        assert!(g.contains(r#""right":"@knock4""#) && g.contains(r#""right":"@knock6""#));
        assert!(g.contains(r#"{"prefix":{"addr":"10.20.0.0","len":16}}"#) && g.contains(r#""192.0.2.7""#));
        assert!(g.contains(r#"{"prefix":{"addr":"2001:db8::","len":32}}"#));
        assert!(g.contains(r#""right":{"set":[22,2222]}"#) && g.contains(r#""right":"new""#));
        assert_eq!(g.matches(r#""drop":null"#).count(), 7);
        // the gate's drop is the last rule: blocks first, then what is let in
        let last = ensure_commands(&gated).pop().unwrap().to_string();
        assert!(last.contains(r#""drop":null"#) && last.contains(r#""ct""#));
        let a = allow_command(&"2001:db8::9".parse().unwrap(), 120).to_string();
        assert!(a.contains(r#""name":"knock6""#) && a.contains(r#""timeout":120"#));
    }
}
