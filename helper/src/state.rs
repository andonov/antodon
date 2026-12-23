// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// Active blocks, kept on disk so `antodon-helper restore` can put them back
// after a reboot with their remaining time (the kernel's sets are empty
// then). Written atomically: a temp file, synced, renamed.

use serde::{Deserialize, Serialize};
use std::fs;
use std::io::Write;
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Block {
    pub ip: String,
    pub direction: String,
    pub expires_at: u64,
    pub created_at: u64,
    pub reason: String,
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct State {
    pub blocks: Vec<Block>,
}

impl State {
    pub fn load(path: &Path) -> State {
        fs::read_to_string(path).ok().and_then(|t| serde_json::from_str(&t).ok()).unwrap_or_default()
    }

    pub fn save(&self, path: &Path) -> Result<(), String> {
        if let Some(dir) = path.parent() {
            fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        }
        let tmp = path.with_extension("tmp");
        let mut f = fs::File::create(&tmp).map_err(|e| e.to_string())?;
        f.write_all(serde_json::to_string_pretty(self).unwrap().as_bytes()).map_err(|e| e.to_string())?;
        f.sync_all().map_err(|e| e.to_string())?;
        fs::rename(&tmp, path).map_err(|e| e.to_string())
    }

    /// Drop what has expired.
    pub fn prune(&mut self, now: u64) {
        self.blocks.retain(|b| b.expires_at > now);
    }

    pub fn put(&mut self, b: Block) {
        self.blocks.retain(|x| !(x.ip == b.ip && x.direction == b.direction));
        self.blocks.push(b);
    }

    pub fn remove(&mut self, ip: &str, direction: &str) -> bool {
        let before = self.blocks.len();
        self.blocks.retain(|x| !(x.ip == ip && x.direction == direction));
        before != self.blocks.len()
    }

    pub fn contains(&self, ip: &str, direction: &str) -> bool {
        self.blocks.iter().any(|x| x.ip == ip && x.direction == direction)
    }
}
