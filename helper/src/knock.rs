// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// Port knocking's receiving end (config knock_port). The kernel copies each
// UDP packet to the knock port to NFLOG group nflog_group (firewall.rs); this
// reads them from netlink (no UDP socket: the unit allows Unix and netlink
// only, and the port stays closed to everyone, ufw drops the packet) and
// queues them for the node:
//
//   knock_take {wait_ms}     the packets that came, waiting up to wait_ms
//                            (25 s at most) for one: [{src, data (hex), at}]
//   allow_ssh {ip, ttl_s}    the node verified a knock (an Ed25519 signature
//                            of a known peer, fresh, not replayed): let ip
//                            reach SSH for ttl_s (1 to knock_max_ttl_s)
//
// The helper judges nothing in a knock but its size and its sender's rate:
// at most 256 bytes, 20 a minute from one address, 256 waiting.

use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::sync::{Condvar, Mutex};
use std::time::Duration;

pub const MAX_DATA: usize = 256;
const MAX_QUEUED: usize = 256;
const PER_SOURCE_PER_MINUTE: usize = 20;
pub const MAX_WAIT_MS: u64 = 25_000;

#[derive(Debug, Clone, PartialEq)]
pub struct Packet {
    pub src: IpAddr,
    pub dport: u16,
    pub data: Vec<u8>,
}

/// An IPv4 or IPv6 packet (as NFLOG gives it, from the IP header): its
/// source, UDP destination port and payload, if it is UDP.
pub fn parse_ip(p: &[u8]) -> Option<Packet> {
    let (src, proto, off) = match p.first()? >> 4 {
        4 => {
            let ihl = ((p[0] & 0x0f) as usize) * 4;
            if p.len() < 20 || ihl < 20 {
                return None;
            }
            (IpAddr::V4(Ipv4Addr::new(p[12], p[13], p[14], p[15])), p[9], ihl)
        }
        6 => {
            if p.len() < 40 {
                return None;
            }
            let mut a = [0u8; 16];
            a.copy_from_slice(&p[8..24]);
            (IpAddr::V6(Ipv6Addr::from(a)), p[6], 40) // no extension headers: a knock has none
        }
        _ => return None,
    };
    if proto != 17 || p.len() < off + 8 {
        return None;
    }
    let udp = &p[off..];
    let dport = u16::from_be_bytes([udp[2], udp[3]]);
    let data = udp[8..].to_vec();
    if data.len() > MAX_DATA {
        return None;
    }
    Some(Packet { src: crate::net::normalise(src), dport, data })
}

// -- the queue ------------------------------------------------------------------

/// The packets waiting, with when they came; per sender, when its recent ones came.
type Waiting = (VecDeque<(Packet, u64)>, HashMap<IpAddr, VecDeque<u64>>);

pub struct Queue {
    inner: Mutex<Waiting>,
    ready: Condvar,
}

impl Default for Queue {
    fn default() -> Self {
        Queue { inner: Mutex::new((VecDeque::new(), HashMap::new())), ready: Condvar::new() }
    }
}

impl Queue {
    /// A packet came at `now`: queued, unless its sender is over its rate or
    /// the queue is full. Whether it was queued.
    pub fn push(&self, p: Packet, now: u64) -> bool {
        let mut g = self.inner.lock().unwrap();
        let (q, rates) = &mut *g;
        rates.retain(|_, ts| {
            while ts.front().is_some_and(|t| *t + 60 <= now) {
                ts.pop_front();
            }
            !ts.is_empty()
        });
        let ts = rates.entry(p.src).or_default();
        if ts.len() >= PER_SOURCE_PER_MINUTE || q.len() >= MAX_QUEUED {
            return false;
        }
        ts.push_back(now);
        q.push_back((p, now));
        self.ready.notify_all();
        true
    }

    /// What is queued, waiting up to wait_ms for something.
    pub fn take(&self, wait_ms: u64) -> Vec<(Packet, u64)> {
        let g = self.inner.lock().unwrap();
        let (mut g, _) = self
            .ready
            .wait_timeout_while(g, Duration::from_millis(wait_ms.min(MAX_WAIT_MS)), |(q, _)| q.is_empty())
            .unwrap();
        g.0.drain(..).collect()
    }
}

pub fn to_json(items: &[(Packet, u64)]) -> Value {
    json!(items.iter().map(|(p, at)| json!({"src": p.src.to_string(), "data": hex(&p.data), "at": at})).collect::<Vec<_>>())
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{:02x}", x)).collect()
}

// -- NFLOG over netlink ---------------------------------------------------------------

const NETLINK_NETFILTER: i32 = 12;
const NFNL_SUBSYS_ULOG: u16 = 4;
const NFULNL_MSG_PACKET: u16 = 0;
const NFULNL_MSG_CONFIG: u16 = 1;
const NFULA_CFG_CMD: u16 = 1;
const NFULA_CFG_MODE: u16 = 2;
const NFULNL_CFG_CMD_BIND: u8 = 1;
const NFULNL_COPY_PACKET: u8 = 2;
const NFULA_PAYLOAD: u16 = 9;
const NLMSG_ERROR: u16 = 2;

fn attr(t: u16, payload: &[u8]) -> Vec<u8> {
    let len = 4 + payload.len();
    let mut a = Vec::with_capacity((len + 3) & !3);
    a.extend_from_slice(&(len as u16).to_ne_bytes());
    a.extend_from_slice(&t.to_ne_bytes());
    a.extend_from_slice(payload);
    a.resize((len + 3) & !3, 0);
    a
}

/// A config message for group: nlmsghdr, nfgenmsg (res_id: the group, big
/// endian), attributes.
pub fn config_message(group: u16, seq: u32, attrs: &[Vec<u8>]) -> Vec<u8> {
    let body: Vec<u8> = attrs.concat();
    let len = 16 + 4 + body.len();
    let mut m = Vec::with_capacity(len);
    m.extend_from_slice(&(len as u32).to_ne_bytes());
    m.extend_from_slice(&((NFNL_SUBSYS_ULOG << 8) | NFULNL_MSG_CONFIG).to_ne_bytes());
    m.extend_from_slice(&((libc::NLM_F_REQUEST | libc::NLM_F_ACK) as u16).to_ne_bytes());
    m.extend_from_slice(&seq.to_ne_bytes());
    m.extend_from_slice(&0u32.to_ne_bytes());
    m.extend_from_slice(&[libc::AF_UNSPEC as u8, 0]);
    m.extend_from_slice(&group.to_be_bytes());
    m.extend_from_slice(&body);
    m
}

/// The payloads (IP packets) of the NFLOG packet messages in a buffer; and
/// any netlink error (a negative errno).
pub fn parse_messages(buf: &[u8]) -> (Vec<Vec<u8>>, Option<i32>) {
    let (mut out, mut err) = (vec![], None);
    let mut off = 0;
    while off + 16 <= buf.len() {
        let len = u32::from_ne_bytes(buf[off..off + 4].try_into().unwrap()) as usize;
        let ty = u16::from_ne_bytes(buf[off + 4..off + 6].try_into().unwrap());
        if len < 16 || off + len > buf.len() {
            break;
        }
        let msg = &buf[off + 16..off + len];
        if ty == NLMSG_ERROR && msg.len() >= 4 {
            let e = i32::from_ne_bytes(msg[0..4].try_into().unwrap());
            if e != 0 {
                err = Some(e);
            }
        } else if ty == (NFNL_SUBSYS_ULOG << 8) | NFULNL_MSG_PACKET && msg.len() >= 4 {
            let mut a = 4;
            while a + 4 <= msg.len() {
                let alen = u16::from_ne_bytes(msg[a..a + 2].try_into().unwrap()) as usize;
                let aty = u16::from_ne_bytes(msg[a + 2..a + 4].try_into().unwrap()) & 0x3fff;
                if alen < 4 || a + alen > msg.len() {
                    break;
                }
                if aty == NFULA_PAYLOAD {
                    out.push(msg[a + 4..a + alen].to_vec());
                }
                a += (alen + 3) & !3;
            }
        }
        off += (len + 3) & !3;
    }
    (out, err)
}

/// Read NFLOG group forever, queueing the UDP packets to port; returns only
/// on a setup error.
pub fn listen(group: u16, port: u16, queue: &Queue, now: fn() -> u64) -> Result<(), String> {
    let fd = unsafe { libc::socket(libc::AF_NETLINK, libc::SOCK_RAW | libc::SOCK_CLOEXEC, NETLINK_NETFILTER) };
    if fd < 0 {
        return Err(format!("netlink socket: {}", std::io::Error::last_os_error()));
    }
    let mut sa: libc::sockaddr_nl = unsafe { std::mem::zeroed() };
    sa.nl_family = libc::AF_NETLINK as u16;
    let salen = std::mem::size_of::<libc::sockaddr_nl>() as u32;
    if unsafe { libc::bind(fd, &sa as *const _ as *const libc::sockaddr, salen) } != 0 {
        return Err(format!("netlink bind: {}", std::io::Error::last_os_error()));
    }
    let mut mode = Vec::from((MAX_DATA as u32 + 128).to_be_bytes());
    mode.extend_from_slice(&[NFULNL_COPY_PACKET, 0]);
    let mut buf = vec![0u8; 65536];
    for (seq, a) in [(1, attr(NFULA_CFG_CMD, &[NFULNL_CFG_CMD_BIND])), (2, attr(NFULA_CFG_MODE, &mode))] {
        let m = config_message(group, seq, &[a]);
        let kernel: libc::sockaddr_nl = { let mut k: libc::sockaddr_nl = unsafe { std::mem::zeroed() }; k.nl_family = libc::AF_NETLINK as u16; k };
        let r = unsafe { libc::sendto(fd, m.as_ptr() as *const libc::c_void, m.len(), 0, &kernel as *const _ as *const libc::sockaddr, salen) };
        if r < 0 {
            return Err(format!("nflog config: {}", std::io::Error::last_os_error()));
        }
        let n = unsafe { libc::recv(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len(), 0) };
        if n < 0 {
            return Err(format!("nflog config: {}", std::io::Error::last_os_error()));
        }
        if let (_, Some(e)) = parse_messages(&buf[..n as usize]) {
            return Err(format!("nflog group {}: {}", group, std::io::Error::from_raw_os_error(-e)));
        }
    }
    loop {
        let n = unsafe { libc::recv(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len(), 0) };
        if n < 0 {
            let e = std::io::Error::last_os_error();
            if e.raw_os_error() == Some(libc::EINTR) || e.raw_os_error() == Some(libc::ENOBUFS) {
                continue; // a burst overflowed the socket: those knocks are lost, the next ones come
            }
            return Err(format!("nflog recv: {}", e));
        }
        for p in parse_messages(&buf[..n as usize]).0.iter().filter_map(|b| parse_ip(b)) {
            if p.dport == port && !queue.push(p.clone(), now()) {
                eprintln!("{}", json!({"time": now(), "knock_dropped": p.src.to_string(), "why": "rate or queue full"}));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn udp4(src: [u8; 4], dport: u16, data: &[u8]) -> Vec<u8> {
        let mut p = vec![0x45, 0, 0, 0, 0, 0, 0, 0, 64, 17, 0, 0];
        p.extend_from_slice(&src);
        p.extend_from_slice(&[203, 0, 113, 10]);
        p.extend_from_slice(&40000u16.to_be_bytes());
        p.extend_from_slice(&dport.to_be_bytes());
        p.extend_from_slice(&((8 + data.len()) as u16).to_be_bytes());
        p.extend_from_slice(&[0, 0]);
        p.extend_from_slice(data);
        p
    }

    #[test]
    fn ip_packets() {
        let p = parse_ip(&udp4([198, 51, 100, 7], 62201, b"AKN1xyz")).unwrap();
        assert_eq!(p, Packet { src: "198.51.100.7".parse().unwrap(), dport: 62201, data: b"AKN1xyz".to_vec() });
        let mut v6 = vec![0x60, 0, 0, 0, 0, 12, 17, 64];
        v6.extend_from_slice(&"2001:db8::7".parse::<Ipv6Addr>().unwrap().octets());
        v6.extend_from_slice(&"2001:db8::1".parse::<Ipv6Addr>().unwrap().octets());
        v6.extend_from_slice(&[0x9c, 0x40, 0xf2, 0xf9, 0, 12, 0, 0, 1, 2, 3, 4]);
        let p6 = parse_ip(&v6).unwrap();
        assert_eq!((p6.src.to_string().as_str(), p6.dport, p6.data.as_slice()), ("2001:db8::7", 62201, &[1u8, 2, 3, 4][..]));
        let mut tcp = udp4([198, 51, 100, 7], 22, b"");
        tcp[9] = 6;
        assert_eq!(parse_ip(&tcp), None);
        assert_eq!(parse_ip(&udp4([198, 51, 100, 7], 62201, &[0u8; MAX_DATA + 1])), None);
        assert_eq!(parse_ip(&[0x45, 0, 1]), None);
        assert_eq!(parse_ip(&[]), None);
    }

    #[test]
    fn netlink_messages() {
        // a packet message: nlmsghdr, nfgenmsg, a prefix attribute and the payload
        let payload = udp4([192, 0, 2, 9], 62201, b"hi");
        let attrs = [attr(10, b"knock\0"), attr(NFULA_PAYLOAD, &payload)].concat();
        let len = 16 + 4 + attrs.len();
        let mut m = Vec::new();
        m.extend_from_slice(&(len as u32).to_ne_bytes());
        m.extend_from_slice(&((NFNL_SUBSYS_ULOG << 8) | NFULNL_MSG_PACKET).to_ne_bytes());
        m.extend_from_slice(&[0; 10]);
        m.extend_from_slice(&[2, 0, 0x1d, 0x03]);
        m.extend_from_slice(&attrs);
        let (ps, err) = parse_messages(&m);
        assert_eq!((ps, err), (vec![payload], None));
        // an error answer to a config message
        let mut e = Vec::new();
        e.extend_from_slice(&36u32.to_ne_bytes());
        e.extend_from_slice(&NLMSG_ERROR.to_ne_bytes());
        e.extend_from_slice(&[0; 10]);
        e.extend_from_slice(&(-1i32).to_ne_bytes());
        e.extend_from_slice(&[0; 16]);
        assert_eq!(parse_messages(&e).1, Some(-1));
        // the bind message: group 7419 big endian in res_id
        let c = config_message(7419, 1, &[attr(NFULA_CFG_CMD, &[NFULNL_CFG_CMD_BIND])]);
        assert_eq!(c.len(), 28);
        assert_eq!(&c[18..20], &7419u16.to_be_bytes());
        assert!(parse_messages(&[1, 2, 3]).0.is_empty());
    }

    #[test]
    fn queue_limits() {
        let q = Queue::default();
        let p = |last: u8| Packet { src: IpAddr::V4(Ipv4Addr::new(198, 51, 100, last)), dport: 1, data: vec![] };
        for _ in 0..PER_SOURCE_PER_MINUTE {
            assert!(q.push(p(1), 1000));
        }
        assert!(!q.push(p(1), 1030), "over its rate");
        assert!(q.push(p(2), 1030), "another sender is not");
        assert!(q.push(p(1), 1060), "a minute later");
        assert_eq!(q.take(0).len(), PER_SOURCE_PER_MINUTE + 2);
        assert!(q.take(10).is_empty());
        let v = to_json(&[(Packet { src: "192.0.2.1".parse().unwrap(), dport: 1, data: vec![0xab, 1] }, 5)]);
        assert_eq!(v, json!([{"src": "192.0.2.1", "data": "ab01", "at": 5}]));
    }
}
