// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// Addresses and ranges: parsing CIDRs, the host's own addresses
// (getifaddrs), and /proc/net/tcp{,6} lines.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

#[derive(Debug, Clone, PartialEq)]
pub struct Cidr {
    pub addr: IpAddr,
    pub prefix: u8,
}

impl Cidr {
    pub fn parse(s: &str) -> Result<Cidr, String> {
        let (a, p) = match s.split_once('/') {
            Some((a, p)) => (a, Some(p)),
            None => (s, None),
        };
        let addr: IpAddr = a.trim().parse().map_err(|_| format!("not an address: {}", s))?;
        let max = if addr.is_ipv4() { 32 } else { 128 };
        let prefix = match p {
            Some(p) => p.trim().parse::<u8>().map_err(|_| format!("bad prefix: {}", s))?,
            None => max,
        };
        if prefix > max {
            return Err(format!("bad prefix: {}", s));
        }
        Ok(Cidr { addr, prefix })
    }

    /// The network's own address (host bits cleared): 10.20.1.2/16 → 10.20.0.0.
    pub fn network(&self) -> IpAddr {
        match self.addr {
            IpAddr::V4(a) => {
                let mask = if self.prefix == 0 { 0 } else { u32::MAX << (32 - self.prefix) };
                IpAddr::V4((u32::from(a) & mask).into())
            }
            IpAddr::V6(a) => {
                let mask = if self.prefix == 0 { 0 } else { u128::MAX << (128 - self.prefix) };
                IpAddr::V6((u128::from(a) & mask).into())
            }
        }
    }

    pub fn contains(&self, ip: &IpAddr) -> bool {
        match (self.addr, normalise(*ip)) {
            (IpAddr::V4(net), IpAddr::V4(x)) => {
                let mask = if self.prefix == 0 { 0 } else { u32::MAX << (32 - self.prefix) };
                (u32::from(net) & mask) == (u32::from(x) & mask)
            }
            (IpAddr::V6(net), IpAddr::V6(x)) => {
                let mask = if self.prefix == 0 { 0 } else { u128::MAX << (128 - self.prefix) };
                (u128::from(net) & mask) == (u128::from(x) & mask)
            }
            _ => false,
        }
    }
}

/// IPv4-mapped IPv6 (::ffff:a.b.c.d) as plain IPv4.
pub fn normalise(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => IpAddr::V4(v4),
            None => IpAddr::V6(v6),
        },
        v4 => v4,
    }
}

/// The host's own addresses, from getifaddrs.
pub fn own_addresses() -> Vec<IpAddr> {
    let mut out = vec![];
    unsafe {
        let mut ifap: *mut libc::ifaddrs = std::ptr::null_mut();
        if libc::getifaddrs(&mut ifap) != 0 {
            return out;
        }
        let mut cur = ifap;
        while !cur.is_null() {
            let sa = (*cur).ifa_addr;
            if !sa.is_null() {
                match (*sa).sa_family as i32 {
                    libc::AF_INET => {
                        let sin = sa as *const libc::sockaddr_in;
                        out.push(IpAddr::V4(Ipv4Addr::from(u32::from_be((*sin).sin_addr.s_addr))));
                    }
                    libc::AF_INET6 => {
                        let sin6 = sa as *const libc::sockaddr_in6;
                        out.push(IpAddr::V6(Ipv6Addr::from((*sin6).sin6_addr.s6_addr)));
                    }
                    _ => {}
                }
            }
            cur = (*cur).ifa_next;
        }
        libc::freeifaddrs(ifap);
    }
    out
}

/// An address and port.
pub type Endpoint = (IpAddr, u16);

/// One /proc/net/tcp{,6} line: (local, remote, state, inode).
pub fn proc_net_line(line: &str) -> Option<(Endpoint, Endpoint, u8, u64)> {
    let f: Vec<&str> = line.split_whitespace().collect();
    if f.len() < 10 || !f[0].ends_with(':') {
        return None;
    }
    let local = hex_addr(f[1])?;
    let remote = hex_addr(f[2])?;
    let state = u8::from_str_radix(f[3], 16).ok()?;
    let inode = f[9].parse().ok()?;
    Some((local, remote, state, inode))
}

/// "0100007F:0016" → (127.0.0.1, 22); IPv6 as four little-endian words.
pub fn hex_addr(s: &str) -> Option<(IpAddr, u16)> {
    let (h, p) = s.split_once(':')?;
    let port = u16::from_str_radix(p, 16).ok()?;
    let ip = match h.len() {
        8 => IpAddr::V4(Ipv4Addr::from(u32::from_str_radix(h, 16).ok()?.to_le_bytes())),
        32 => {
            let mut b = [0u8; 16];
            for i in 0..4 {
                let w = u32::from_str_radix(&h[i * 8..i * 8 + 8], 16).ok()?;
                b[i * 4..i * 4 + 4].copy_from_slice(&w.to_le_bytes());
            }
            normalise(IpAddr::V6(Ipv6Addr::from(b)))
        }
        _ => return None,
    };
    Some((ip, port))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cidrs() {
        let c = Cidr::parse("192.168.0.0/16").unwrap();
        assert!(c.contains(&"192.168.4.5".parse().unwrap()));
        assert!(!c.contains(&"192.169.0.1".parse().unwrap()));
        assert!(c.contains(&"::ffff:192.168.1.1".parse().unwrap()));
        let one = Cidr::parse("203.0.113.9").unwrap();
        assert_eq!(one.prefix, 32);
        assert!(Cidr::parse("2001:db8::/32").unwrap().contains(&"2001:db8:1::5".parse().unwrap()));
        assert!(Cidr::parse("10.0.0.0/33").is_err());
        assert!(Cidr::parse("nonsense").is_err());
        assert!(Cidr::parse("0.0.0.0/0").unwrap().contains(&"8.8.8.8".parse().unwrap()));
    }

    #[test]
    fn proc_net() {
        assert_eq!(hex_addr("0100007F:0016"), Some(("127.0.0.1".parse().unwrap(), 22)));
        assert_eq!(hex_addr("0000000000000000FFFF00000100007F:01BB"), Some(("127.0.0.1".parse().unwrap(), 443)));
        let l = "   3: 0500000A:0016 0900710B:A000 01 00000000:00000000 00:00000000 00000000     0        0 4242 1";
        let (local, remote, st, inode) = proc_net_line(l).unwrap();
        assert_eq!(local, ("10.0.0.5".parse().unwrap(), 22));
        assert_eq!(remote, ("11.113.0.9".parse().unwrap(), 40960));
        assert_eq!((st, inode), (1, 4242));
        assert_eq!(proc_net_line("  sl  local_address rem_address"), None);
    }

    #[test]
    fn own_addresses_include_loopback() {
        assert!(own_addresses().iter().any(|a| a.is_loopback()));
    }
}
