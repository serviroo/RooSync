use std::fmt::Write as _;
use std::net::{Ipv4Addr, Ipv6Addr};

pub const SCHEME: &str = "roosync";
pub const AUTHORITY: &str = "pair";
pub const PATH: &str = "/v1";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Invite {
    pub id: String,
    pub endpoint_v4: Option<std::net::IpAddr>,
    pub endpoint_port: u16,
    pub endpoint_is_v6: bool,
}

impl Invite {
    pub fn endpoint(&self) -> String {
        match &self.endpoint_v4 {
            Some(ip) => {
                if ip.is_ipv6() {
                    format!("[{}]:{}", ip, self.endpoint_port)
                } else {
                    format!("{}:{}", ip, self.endpoint_port)
                }
            }
            None => String::new(),
        }
    }

    pub fn address(&self) -> String {
        format!("tcp://{}", self.endpoint())
    }

    pub fn network(&self) -> String {
        match &self.endpoint_v4 {
            Some(ip) => match ip {
                std::net::IpAddr::V4(_) => format!("{}/32", ip),
                std::net::IpAddr::V6(_) => format!("{}/128", ip),
            },
            None => String::new(),
        }
    }

    pub fn fingerprint(&self) -> String {
        let compact: String = self.id.chars().filter(|c| *c != '-').collect();
        compact.chars().take(14).collect()
    }

    pub fn url(&self) -> String {
        format!(
            "{}://{}{}?id={}&endpoint={}",
            SCHEME,
            AUTHORITY,
            PATH,
            self.id,
            percent_encode_endpoint(&self.endpoint())
        )
    }
}

fn percent_encode_endpoint(raw: &str) -> String {
    let mut out = String::new();
    for b in raw.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => out.push(b as char),
            _ => {
                let _ = write!(out, "%{:02X}", b);
            }
        }
    }
    out
}

pub fn valid_node_addr(ip: &std::net::IpAddr) -> Result<(), String> {
    match ip {
        std::net::IpAddr::V4(v4) => {
            let oct = v4.octets();
            let in_range = oct[0] == 100 && (oct[1] & 0xC0) == 64;
            if !in_range {
                return Err(format!("{} is not inside the Tailscale IPv4 range 100.64.0.0/10", ip));
            }
            if oct[0] == 100 && oct[1] == 100 && oct[2] == 0 {
                return Err(format!("{} is inside the Tailscale service range 100.100.0.0/24, not a device", ip));
            }
            if oct[0] == 100 && oct[1] == 100 && oct[2] == 100 {
                return Err(format!("{} is inside the Tailscale service range 100.100.100.0/24, not a device", ip));
            }
            if oct[0] == 100 && oct[1] == 115 && (oct[2] == 92 || oct[2] == 93) {
                return Err(format!("{} is inside the Tailscale service range 100.115.92.0/23, not a device", ip));
            }
            if *v4 == Ipv4Addr::new(100, 101, 102, 103) {
                return Err(format!("{} is a Tailscale service address, not a device", ip));
            }
        }
        std::net::IpAddr::V6(v6) => {
            let segments = v6.segments();
            let in_range = segments[0] == 0xfd7a && segments[1] == 0x115c && segments[2] == 0xa1e0;
            if !in_range {
                return Err(format!("{} is not inside the Tailscale IPv6 range fd7a:115c:a1e0::/48", ip));
            }
            if *v6 == "::1".parse::<Ipv6Addr>().unwrap() {
                return Err(format!("{} is not a routable tailnet device address", ip));
            }
            if v6.segments()[3] == 0 && v6.segments()[4] == 0 && v6.segments()[5] == 0 && v6.segments()[6] == 0 && v6.segments()[7] == 0x53 {
                return Err(format!("{} is a Tailscale service address, not a device", ip));
            }
        }
    }
    Ok(())
}

pub fn canonical_device_id(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if is_canonical_device_id(trimmed) {
        return Ok(trimmed.to_string());
    }
    let mut compacted = [0u8; 56];
    let mut len = 0usize;
    for &b in trimmed.as_bytes() {
        if b > 127 {
            return Err("the device ID must be plain ASCII base32".into());
        }
        if matches!(b, b'-' | b' ' | b'\t' | b'\n' | b'\r') {
            continue;
        }
        if len >= 56 {
            return Err("the device ID must be 56 base32 characters".into());
        }
        let upper = if b.is_ascii_lowercase() { b - 32 } else { b };
        if !((b'A'..=b'Z').contains(&upper) || (b'2'..=b'7').contains(&upper)) {
            return Err("the device ID contains characters outside the base32 alphabet".into());
        }
        compacted[len] = upper;
        len += 1;
    }
    if len != 56 {
        return Err("the device ID must be 56 base32 characters".into());
    }
    let mut out = [0u8; 63];
    for block in 0..8 {
        if block > 0 {
            out[block * 8 - 1] = b'-';
        }
        out[block * 8..block * 8 + 7].copy_from_slice(&compacted[block * 7..(block + 1) * 7]);
    }
    Ok(String::from_utf8(out.to_vec()).unwrap())
}

pub fn is_canonical_device_id(id: &str) -> bool {
    if id.len() != 63 {
        return false;
    }
    let bytes = id.as_bytes();
    for block in 0..8 {
        for i in 0..7 {
            let c = bytes[block * 8 + i];
            if !((b'A'..=b'Z').contains(&c) || (b'2'..=b'7').contains(&c)) {
                return false;
            }
        }
        if block < 7 && bytes[block * 8 + 7] != b'-' {
            return false;
        }
    }
    true
}

fn parse_endpoint(raw: &str) -> Result<(std::net::IpAddr, u16), String> {
    if raw.is_empty() {
        return Err("the invite endpoint is empty".into());
    }
    if raw.contains('%') || raw.contains(' ') {
        return Err("the invite endpoint must be numeric and unescaped".into());
    }
    let (host, port) = if let Some(stripped) = raw.strip_prefix('[') {
        let end = stripped.find(']').ok_or("the invite endpoint is not a numeric address and port")?;
        let addr: Ipv6Addr = stripped[..end].parse().map_err(|_| "the invite endpoint is not a numeric address and port".to_string())?;
        let port_part = stripped[end + 1..].strip_prefix(':').ok_or("the invite endpoint is not a numeric address and port")?;
        let port: u16 = port_part.parse().map_err(|_| "the invite endpoint is not a numeric address and port".to_string())?;
        (std::net::IpAddr::V6(addr), port)
    } else {
        let pos = raw.rfind(':').ok_or("the invite endpoint is not a numeric address and port")?;
        let addr: Ipv4Addr = raw[..pos].parse().map_err(|_| "the invite endpoint is not a numeric address and port".to_string())?;
        let port: u16 = raw[pos + 1..].parse().map_err(|_| "the invite endpoint is not a numeric address and port".to_string())?;
        (std::net::IpAddr::V4(addr), port)
    };
    if port == 0 {
        return Err("the invite port must be between 1 and 65535".into());
    }
    valid_node_addr(&host)?;
    Ok((host, port))
}

pub fn parse_invite(raw: &str) -> Result<Invite, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("the invite is empty".into());
    }
    let prefix = format!("{}://{}{}?", SCHEME, AUTHORITY, PATH);
    if !trimmed.starts_with(&prefix) {
        if !trimmed.starts_with(&format!("{}://", SCHEME)) {
            return Err(format!("the invite must use the {}:// scheme", SCHEME));
        }
        let rest = &trimmed[SCHEME.len() + 3..];
        if !rest.starts_with(AUTHORITY) {
            return Err(format!("the invite authority must be {:?}", AUTHORITY));
        }
        return Err(format!("the invite version path must be {:?}", PATH));
    }
    let query = &trimmed[prefix.len()..];
    if query.contains('#') {
        return Err("the invite must not contain a fragment".into());
    }
    let mut id: Option<String> = None;
    let mut endpoint: Option<String> = None;
    let mut count = 0;
    for pair in query.split('&') {
        if pair.is_empty() {
            continue;
        }
        count += 1;
        let (key, value) = match pair.split_once('=') {
            Some(kv) => kv,
            None => return Err("the invite query is malformed".into()),
        };
        let value = percent_decode(value)?;
        match key {
            "id" => {
                if id.is_some() {
                    return Err("the invite key \"id\" must appear exactly once".into());
                }
                id = Some(value);
            }
            "endpoint" => {
                if endpoint.is_some() {
                    return Err("the invite key \"endpoint\" must appear exactly once".into());
                }
                endpoint = Some(value);
            }
            other => return Err(format!("the invite key {:?} is not part of the v1 schema", other)),
        }
    }
    if count != 2 {
        return Err("the invite must contain exactly an id and an endpoint".into());
    }
    let id = canonical_device_id(&id.ok_or("the invite must contain exactly an id and an endpoint")?)?;
    let (addr, port) = parse_endpoint(&endpoint.ok_or("the invite must contain exactly an id and an endpoint")?)?;
    Ok(Invite {
        id,
        endpoint_v4: Some(addr),
        endpoint_port: port,
        endpoint_is_v6: addr.is_ipv6(),
    })
}

fn percent_decode(raw: &str) -> Result<String, String> {
    let mut out = Vec::new();
    let bytes = raw.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return Err("the invite query is malformed".into());
            }
            let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).map_err(|_| "the invite query is malformed".to_string())?;
            let value = u8::from_str_radix(hex, 16).map_err(|_| "the invite query is malformed".to_string())?;
            out.push(value);
            i += 3;
        } else if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).map_err(|_| "the invite query is malformed".to_string())
}

pub const LAN_ONLY_RANGES: [&str; 8] = [
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "169.254.0.0/16",
    "127.0.0.0/8",
    "fc00::/7",
    "fe80::/10",
    "::1/128",
];

pub const TAILSCALE_ULA_DENY: &str = "!fd7a:115c:a1e0::/48";

#[derive(Debug, Clone, Copy, PartialEq)]
struct Prefix {
    is_v4: bool,
    bits: u8,
    v4: u32,
    v6: u128,
}

const LAN_ONLY_PREFIXES: [Prefix; 8] = [
    Prefix { is_v4: true, bits: 8, v4: 0x0A00_0000, v6: 0 },
    Prefix { is_v4: true, bits: 12, v4: 0xAC10_0000, v6: 0 },
    Prefix { is_v4: true, bits: 16, v4: 0xC0A8_0000, v6: 0 },
    Prefix { is_v4: true, bits: 16, v4: 0xA9FE_0000, v6: 0 },
    Prefix { is_v4: true, bits: 8, v4: 0x7F00_0000, v6: 0 },
    Prefix { is_v4: false, bits: 7, v4: 0, v6: 0xfc00_0000_0000_0000_0000_0000_0000_0000 },
    Prefix { is_v4: false, bits: 10, v4: 0, v6: 0xfe80_0000_0000_0000_0000_0000_0000_0000 },
    Prefix { is_v4: false, bits: 128, v4: 0, v6: 1 },
];

fn parse_prefix(raw: &str) -> Result<Prefix, String> {
    let (addr, bits) = raw.split_once('/').ok_or_else(|| format!("the network rule {:?} is not a valid prefix", raw))?;
    if let Ok(v4) = addr.parse::<Ipv4Addr>() {
        let bits: u8 = bits.parse().map_err(|_| format!("the network rule {:?} is not a valid prefix", raw))?;
        return Ok(Prefix {
            is_v4: true,
            bits,
            v4: u32::from(v4),
            v6: 0,
        });
    }
    if let Ok(v6) = addr.parse::<Ipv6Addr>() {
        let bits: u8 = bits.parse().map_err(|_| format!("the network rule {:?} is not a valid prefix", raw))?;
        return Ok(Prefix {
            is_v4: false,
            bits,
            v4: 0,
            v6: u128::from(v6),
        });
    }
    Err(format!("the network rule {:?} is not a valid prefix", raw))
}

fn prefix_contains(outer: &Prefix, inner_addr: &Prefix) -> bool {
    if outer.is_v4 != inner_addr.is_v4 {
        return false;
    }
    if outer.is_v4 {
        if outer.bits == 0 {
            return true;
        }
        let mask = u32::MAX << (32 - outer.bits);
        (inner_addr.v4 & mask) == (outer.v4 & mask)
    } else {
        if outer.bits == 0 {
            return true;
        }
        let mask = u128::MAX << (128 - outer.bits);
        (inner_addr.v6 & mask) == (outer.v6 & mask)
    }
}

fn format_prefix(prefix: &Prefix, bits: u8, value_v4: u32, value_v6: u128) -> String {
    if prefix.is_v4 {
        format!("{}/{}", Ipv4Addr::from(value_v4), bits)
    } else {
        format!("{}/{}", Ipv6Addr::from(value_v6), bits)
    }
}

fn narrower_if_overlapping(rule: &Prefix, lan: &Prefix) -> Option<String> {
    if rule.is_v4 != lan.is_v4 {
        return None;
    }
    if rule.bits >= lan.bits {
        if prefix_contains(lan, rule) {
            return Some(format_prefix(rule, rule.bits, rule.v4, rule.v6));
        }
        return None;
    }
    if prefix_contains(rule, lan) {
        return Some(format_prefix(lan, lan.bits, lan.v4, lan.v6));
    }
    None
}

pub fn intersect_for_lan_only(rules: &[String]) -> Result<Vec<String>, String> {
    intersect_with_prefixes(rules, &LAN_ONLY_PREFIXES, &[TAILSCALE_ULA_DENY])
}

pub fn intersect_with_ranges(rules: &[String], ranges: &[&str], extra_deny: &[&str]) -> Result<Vec<String>, String> {
    let mut prefixes = Vec::with_capacity(ranges.len());
    for lan in ranges {
        prefixes.push(parse_prefix(lan)?);
    }
    intersect_with_prefixes(rules, &prefixes, extra_deny)
}

fn intersect_with_prefixes(rules: &[String], ranges: &[Prefix], extra_deny: &[&str]) -> Result<Vec<String>, String> {
    let mut positive: Vec<String> = rules.to_vec();
    if positive.is_empty() {
        positive = vec!["0.0.0.0/0".to_string(), "::/0".to_string()];
    }
    let mut out: Vec<String> = extra_deny.iter().map(|s| s.to_string()).collect();
    let mut any_positive = false;
    for rule in &positive {
        let (raw, deny) = match rule.strip_prefix('!') {
            Some(rest) => (rest, true),
            None => (rule.as_str(), false),
        };
        let rule_prefix = parse_prefix(raw)?;
        if deny {
            out.push(rule.clone());
            continue;
        }
        for lan_prefix in ranges {
            if lan_prefix.is_v4 != rule_prefix.is_v4 {
                continue;
            }
            if let Some(narrower) = narrower_if_overlapping(&rule_prefix, lan_prefix) {
                if !out.contains(&narrower) {
                    out.push(narrower);
                }
                any_positive = true;
            }
        }
    }
    if !any_positive {
        return Ok(vec!["!0.0.0.0/0".to_string(), "!::/0".to_string()]);
    }
    Ok(out)
}

const LUHN_BASE32: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

fn luhn32(s: &str) -> char {
    let mut factor = 1usize;
    let mut sum = 0usize;
    let n = 32usize;
    for b in s.bytes() {
        let codepoint = LUHN_BASE32.iter().position(|c| *c == b).unwrap_or(0);
        let mut addend = factor * codepoint;
        factor = if factor == 2 { 1 } else { 2 };
        addend = (addend / n) + (addend % n);
        sum += addend;
    }
    let remainder = sum % n;
    LUHN_BASE32[(n - remainder) % n] as char
}

pub fn device_id_from_sha256(sum: &[u8; 32]) -> String {
    let encoded = base32::encode(base32::Alphabet::Rfc4648 { padding: false }, sum);
    let mut with_check = String::with_capacity(56);
    for i in 0..4 {
        let part = &encoded[i * 13..(i + 1) * 13];
        with_check.push_str(part);
        with_check.push(luhn32(part));
    }
    let mut out = String::with_capacity(63);
    for i in 0..8 {
        if i > 0 {
            out.push('-');
        }
        out.push_str(&with_check[i * 7..(i + 1) * 7]);
    }
    out
}
