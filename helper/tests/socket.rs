// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// The binary end to end: serving on a socket with the dry-run backend.

use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::time::Duration;

struct Server {
    child: Child,
    dir: PathBuf,
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn start(name: &str, allowed_uid: u32) -> Server {
    let dir = std::env::temp_dir().join(format!("helper-it-{}-{}", name, std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    // socket_group empty: the socket stays in our own group
    let cfg = format!(
        "socket = \"{d}/helper.sock\"\nsocket_group = \"\"\nallowed_uid = {uid}\nnever_block = [\"192.168.0.0/16\"]\n\
         state_file = \"{d}/blocks.json\"\nbackend = \"dry-run:{d}/nft.jsonl\"\n",
        d = dir.display(), uid = allowed_uid);
    std::fs::write(dir.join("helper.toml"), cfg).unwrap();
    let child = Command::new(env!("CARGO_BIN_EXE_antodon-helper"))
        .args(["serve", "--config", dir.join("helper.toml").to_str().unwrap()])
        .spawn()
        .unwrap();
    let sock = dir.join("helper.sock");
    for _ in 0..100 {
        if sock.exists() {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    Server { child, dir }
}

fn ask(sock: &Path, lines: &[&str]) -> Vec<serde_json::Value> {
    let mut s = UnixStream::connect(sock).unwrap();
    s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    let mut r = BufReader::new(s.try_clone().unwrap());
    lines
        .iter()
        .map(|l| {
            writeln!(s, "{}", l).unwrap();
            let mut out = String::new();
            r.read_line(&mut out).unwrap();
            serde_json::from_str(&out).unwrap()
        })
        .collect()
}

fn uid() -> u32 {
    unsafe { libc::getuid() }
}

#[test]
fn serves_requests() {
    let srv = start("serve", uid());
    let sock = srv.dir.join("helper.sock");
    let mode = std::fs::metadata(&sock).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o660);
    let rs = ask(&sock, &[
        r#"{"id":"a","action":"ping"}"#,
        r#"{"id":"b","action":"block_ip","params":{"ip":"203.0.113.9","ttl_s":600}}"#,
        r#"{"id":"c","action":"block_ip","params":{"ip":"192.168.1.10","ttl_s":600}}"#,
        r#"{"id":"d","action":"firewall_state"}"#,
    ]);
    assert_eq!(rs[0]["result"]["pong"], true);
    assert_eq!(rs[1]["ok"], true, "{}", rs[1]);
    assert_eq!(rs[2]["error"]["code"], "lockout");
    assert_eq!(rs[3]["result"]["blocks"][0]["ip"], "203.0.113.9");
    let log = std::fs::read_to_string(srv.dir.join("nft.jsonl")).unwrap();
    assert!(log.contains(r#""timeout":600"#));
    // a line over 64 KB is refused and the connection closed
    let long = format!(r#"{{"action":"ping","pad":"{}"}}"#, "x".repeat(70_000));
    let rs = ask(&sock, &[&long]);
    assert_eq!(rs[0]["error"]["code"], "bad_request");
}

#[test]
fn refuses_other_users() {
    let srv = start("uid", uid().wrapping_add(4242));
    let rs = ask(&srv.dir.join("helper.sock"), &[r#"{"action":"ping"}"#]);
    assert_eq!(rs[0]["error"]["code"], "not_permitted");
}
