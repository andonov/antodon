// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// antodon-helper — the only part of Antodon that changes the system (spec
// §13). A fixed, typed set of actions behind a Unix socket; no generic
// exec. Run by systemd as root with only CAP_NET_ADMIN.
//
//   antodon-helper [serve]         listen on the socket (default)
//   antodon-helper restore         at boot: the table and the active blocks again
//   antodon-helper flush           console recovery: remove Antodon's table and blocks
//   antodon-helper check-config    read the configuration and say what it is
//
// With knock_port set, serve also reads the knocks the kernel copies to
// NFLOG (knock.rs) for the node to verify.
//   --config PATH                  default /etc/antodon/helper.toml

mod config;
mod files;
mod firewall;
mod inspect;
mod knock;
mod net;
mod protocol;
mod server;
mod sessions;
mod state;

use std::path::PathBuf;
use std::sync::Arc;

fn main() {
    let mut args = std::env::args().skip(1);
    let mut cmd = String::from("serve");
    let mut config = PathBuf::from("/etc/antodon/helper.toml");
    while let Some(a) = args.next() {
        match a.as_str() {
            "--config" => config = args.next().map(PathBuf::from).unwrap_or(config),
            "serve" | "restore" | "flush" | "check-config" => cmd = a,
            other => die(&format!("unknown argument: {} (serve | restore | flush | check-config, --config PATH)", other)),
        }
    }
    let cfg = config::Config::load(&config).unwrap_or_else(|e| die(&e));
    if cmd == "check-config" {
        println!("{:#?}", cfg);
        return;
    }
    let backend = firewall::backend(&cfg.backend, cfg.nft.clone());
    let ports = cfg.ssh_ports.clone();
    // the age of SSH connections, sampled every 5 s (sessions.rs: only an
    // authenticated connection outlives sshd's grace time)
    let roots = sessions::default_roots();
    let tracker = Arc::new(sessions::Tracker::new(server::now(), &sessions::ssh_connections(&roots, &ports)));
    if cmd == "serve" {
        let (t, p) = (tracker.clone(), ports.clone());
        std::thread::spawn(move || loop {
            std::thread::sleep(std::time::Duration::from_secs(5));
            t.sample(server::now(), &sessions::ssh_connections(&sessions::default_roots(), &p));
        });
    }
    let vpn = cfg.vpn_status_files.clone();
    let peers: server::PeersFn = Box::new(move || {
        let mut p = sessions::live_peers(&sessions::default_roots(), &ports, &tracker, server::now());
        p.extend(sessions::vpn_peers(&vpn));
        p
    });
    let helper = server::Helper::new(cfg, backend, peers).unwrap_or_else(|e| die(&e));
    let result = match cmd.as_str() {
        "restore" => helper.restore().map(|n| println!("restored {} block(s)", n)),
        "flush" => helper.flush().map(|_| println!("Antodon's firewall table and blocks removed")),
        _ => {
            let helper = Arc::new(helper);
            if let Some(port) = helper.cfg.knock_port {
                // the knock rules (and the gate) from the start
                if let Err(e) = helper.ensure() {
                    eprintln!("{}", serde_json::json!({"time": server::now(), "error": "cannot set up the firewall table", "why": e}));
                }
                let (q, group) = (helper.knocks.clone(), helper.cfg.knock_nflog_group);
                std::thread::spawn(move || loop {
                    if let Err(e) = knock::listen(group, port, &q, server::now) {
                        eprintln!("{}", serde_json::json!({"time": server::now(), "error": "knocks cannot be read", "why": e}));
                    }
                    std::thread::sleep(std::time::Duration::from_secs(30));
                });
                eprintln!("{}", serde_json::json!({"time": server::now(), "knock_port": port, "nflog_group": group,
                                                   "ssh_gate": helper.cfg.ssh_gate}));
            }
            server::serve(helper)
        }
    };
    if let Err(e) = result {
        die(&e);
    }
}

fn die(msg: &str) -> ! {
    eprintln!("antodon-helper: {}", msg);
    std::process::exit(1);
}
