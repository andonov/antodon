// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// The wire protocol: one JSON object per line each way.
//   → {"id": 1, "action": "block_ip", "params": {"ip": "203.0.113.9", "ttl_s": 86400, ...}}
//   ← {"id": 1, "ok": true, "result": {...}}  |  {"id": 1, "ok": false, "error": {"code", "message"}}
// Actions: ping, firewall_state, block_ip, unblock_ip; read-only views for
// the firewall audit: net_snapshot, docker_snapshot (inspect.rs); port
// knocking: knock_take, allow_ssh (knock.rs); the integrity checks:
// file_states (files.rs, read only). Unknown actions
// and unknown fields are refused: nothing outside this list can be asked.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    #[serde(default)]
    pub id: Value,
    pub action: String,
    #[serde(default)]
    pub params: Value,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Direction {
    In,
    Out,
    Both,
}

impl Direction {
    /// The concrete directions a request covers.
    pub fn each(self) -> Vec<Direction> {
        match self {
            Direction::Both => vec![Direction::In, Direction::Out],
            d => vec![d],
        }
    }
    pub fn name(self) -> &'static str {
        match self {
            Direction::In => "in",
            Direction::Out => "out",
            Direction::Both => "both",
        }
    }
}

fn default_in() -> Direction {
    Direction::In
}
fn default_both() -> Direction {
    Direction::Both
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BlockIp {
    pub ip: String,
    #[serde(default = "default_in")]
    pub direction: Direction,
    pub ttl_s: u64,
    #[serde(default)]
    pub reason: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct KnockTake {
    #[serde(default)]
    pub wait_ms: u64,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AllowSsh {
    pub ip: String,
    pub ttl_s: u64,
    #[serde(default)]
    pub peer: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UnblockIp {
    pub ip: String,
    #[serde(default = "default_both")]
    pub direction: Direction,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NoParams {}

#[derive(Debug)]
pub enum Action {
    Ping,
    FirewallState,
    BlockIp(BlockIp),
    UnblockIp(UnblockIp),
    NetSnapshot,
    DockerSnapshot,
    KnockTake(KnockTake),
    AllowSsh(AllowSsh),
    FileStates,
}

#[derive(Debug, PartialEq)]
pub struct Failure {
    pub code: &'static str,
    pub message: String,
}

impl Failure {
    pub fn new(code: &'static str, message: impl Into<String>) -> Failure {
        Failure { code, message: message.into() }
    }
}

pub fn action(req: &Request) -> Result<Action, Failure> {
    let params = if req.params.is_null() { json!({}) } else { req.params.clone() };
    let bad = |e: serde_json::Error| Failure::new("bad_request", e.to_string());
    match req.action.as_str() {
        "ping" => serde_json::from_value::<NoParams>(params).map(|_| Action::Ping).map_err(bad),
        "firewall_state" => serde_json::from_value::<NoParams>(params).map(|_| Action::FirewallState).map_err(bad),
        "block_ip" => serde_json::from_value(params).map(Action::BlockIp).map_err(bad),
        "unblock_ip" => serde_json::from_value(params).map(Action::UnblockIp).map_err(bad),
        "net_snapshot" => serde_json::from_value::<NoParams>(params).map(|_| Action::NetSnapshot).map_err(bad),
        "docker_snapshot" => serde_json::from_value::<NoParams>(params).map(|_| Action::DockerSnapshot).map_err(bad),
        "knock_take" => serde_json::from_value(params).map(Action::KnockTake).map_err(bad),
        "allow_ssh" => serde_json::from_value(params).map(Action::AllowSsh).map_err(bad),
        "file_states" => serde_json::from_value::<NoParams>(params).map(|_| Action::FileStates).map_err(bad),
        other => Err(Failure::new("unknown_action", format!("not an action of this helper: {}", other))),
    }
}

pub fn ok(id: &Value, result: Value) -> Value {
    json!({"id": id, "ok": true, "result": result})
}

pub fn error(id: &Value, f: &Failure) -> Value {
    json!({"id": id, "ok": false, "error": {"code": f.code, "message": f.message}})
}

#[cfg(test)]
mod tests {
    use super::*;

    fn req(s: &str) -> Request {
        serde_json::from_str(s).unwrap()
    }

    #[test]
    fn parses_actions() {
        match action(&req(r#"{"id":1,"action":"block_ip","params":{"ip":"203.0.113.9","ttl_s":60}}"#)).unwrap() {
            Action::BlockIp(b) => assert_eq!((b.ip.as_str(), b.direction, b.ttl_s), ("203.0.113.9", Direction::In, 60)),
            other => panic!("{:?}", other),
        }
        assert!(matches!(action(&req(r#"{"action":"ping"}"#)).unwrap(), Action::Ping));
        match action(&req(r#"{"action":"unblock_ip","params":{"ip":"::1"}}"#)).unwrap() {
            Action::UnblockIp(u) => assert_eq!(u.direction, Direction::Both),
            other => panic!("{:?}", other),
        }
    }

    #[test]
    fn refuses_what_it_does_not_know() {
        assert_eq!(action(&req(r#"{"action":"exec","params":{"cmd":"id"}}"#)).unwrap_err().code, "unknown_action");
        assert_eq!(action(&req(r#"{"action":"block_ip","params":{"ip":"1.2.3.4","ttl_s":5,"cmd":"x"}}"#)).unwrap_err().code, "bad_request");
        assert_eq!(action(&req(r#"{"action":"block_ip","params":{"ip":"1.2.3.4","ttl_s":5,"direction":"sideways"}}"#)).unwrap_err().code, "bad_request");
        assert_eq!(action(&req(r#"{"action":"block_ip","params":{"ip":"1.2.3.4"}}"#)).unwrap_err().code, "bad_request");
        assert_eq!(action(&req(r#"{"action":"ping","params":{"x":1}}"#)).unwrap_err().code, "bad_request");
        assert!(serde_json::from_str::<Request>(r#"{"action":"ping","extra":1}"#).is_err());
    }
}
