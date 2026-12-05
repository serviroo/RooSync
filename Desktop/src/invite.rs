use std::fmt::Write as _;
use std::net::Ipv4Addr;

pub struct Invite {
    pub id: String,
    pub endpoint: std::net::SocketAddr,
}

impl Invite {
    pub fn url(&self) -> String {
        format!(
            "roosync://pair/v1?id={}&endpoint={}",
            self.id,
            percent_encode_endpoint(&self.endpoint.to_string())
        )
    }
}

fn percent_encode_endpoint(raw: &str) -> String {
    let mut out = String::new();
    for b in raw.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                out.push(b as char)
            }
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
                return Err(format!(
                    "{} is not inside the Tailscale IPv4 range 100.64.0.0/10",
                    ip
                ));
            }
            if oct[0] == 100 && oct[1] == 100 && oct[2] == 0 {
                return Err(format!(
                    "{} is inside the Tailscale service range 100.100.0.0/24, not a device",
                    ip
                ));
            }
            if oct[0] == 100 && oct[1] == 100 && oct[2] == 100 {
                return Err(format!(
                    "{} is inside the Tailscale service range 100.100.100.0/24, not a device",
                    ip
                ));
            }
            if oct[0] == 100 && oct[1] == 115 && (oct[2] == 92 || oct[2] == 93) {
                return Err(format!(
                    "{} is inside the Tailscale service range 100.115.92.0/23, not a device",
                    ip
                ));
            }
            if *v4 == Ipv4Addr::new(100, 101, 102, 103) {
                return Err(format!(
                    "{} is a Tailscale service address, not a device",
                    ip
                ));
            }
        }
        std::net::IpAddr::V6(v6) => {
            let segments = v6.segments();
            let in_range = segments[0] == 0xfd7a && segments[1] == 0x115c && segments[2] == 0xa1e0;
            if !in_range {
                return Err(format!(
                    "{} is not inside the Tailscale IPv6 range fd7a:115c:a1e0::/48",
                    ip
                ));
            }
            if v6.segments()[3] == 0
                && v6.segments()[4] == 0
                && v6.segments()[5] == 0
                && v6.segments()[6] == 0
                && v6.segments()[7] == 0x53
            {
                return Err(format!(
                    "{} is a Tailscale service address, not a device",
                    ip
                ));
            }
        }
    }
    Ok(())
}

pub fn canonical_device_id(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.bytes().any(|b| b > 127) {
        return Err("the device ID must be plain ASCII base32".into());
    }
    let compacted: String = trimmed
        .chars()
        .filter(|c| !matches!(c, '-' | ' ' | '\t' | '\n' | '\r'))
        .collect();
    if compacted.len() != 56 {
        return Err("the device ID must be 56 base32 characters".into());
    }
    let upper = compacted.to_uppercase();
    if !upper
        .bytes()
        .all(|c| (b'A'..=b'Z').contains(&c) || (b'2'..=b'7').contains(&c))
    {
        return Err("the device ID contains characters outside the base32 alphabet".into());
    }
    let mut canonical = String::new();
    for i in 0..8 {
        if i > 0 {
            canonical.push('-');
        }
        canonical.push_str(&upper[i * 7..(i + 1) * 7]);
    }
    Ok(canonical)
}
