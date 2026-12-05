use serde::Deserialize;
use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr, TcpStream};
use std::time::Duration;

#[derive(Deserialize, Default)]
pub struct SystemStatus {
    #[serde(rename = "myID", default)]
    pub my_id: String,
    #[serde(rename = "connectionServiceStatus", default)]
    pub connection_service_status: HashMap<String, ListenerStatus>,
}

#[derive(Deserialize, Default)]
pub struct ListenerStatus {
    #[serde(default)]
    pub error: Option<String>,
    #[serde(rename = "lanAddresses", default)]
    pub lan_addresses: Vec<String>,
}

pub fn get_system_status(client: &crate::syncconfig::RestClient) -> Result<SystemStatus, String> {
    let data = client.get("/rest/system/status")?;
    serde_json::from_slice(&data).map_err(|e| {
        format!(
            "the Syncthing GUI returned an unexpected system status: {}",
            e
        )
    })
}

fn bound_port(lan_addresses: &[String]) -> u16 {
    let mut port: u16 = 0;
    for entry in lan_addresses {
        let rest = entry.splitn(2, "://").nth(1).unwrap_or(entry);
        let port_text = rest.rsplit_once(':').map(|(_, p)| p).unwrap_or("");
        let parsed: u32 = match port_text.parse() {
            Ok(p) => p,
            Err(_) => continue,
        };
        if !(1..=65535).contains(&parsed) {
            continue;
        }
        if port == 0 {
            port = parsed as u16;
            continue;
        }
        if port != parsed as u16 {
            return 0;
        }
    }
    port
}

fn lan_socket(entry: &str) -> Option<SocketAddr> {
    let rest = entry.split_once("://").map_or(entry, |(_, r)| r);
    rest.split(['/', '?']).next()?.parse().ok()
}

pub fn bound_endpoint(
    hosts: &[IpAddr],
    services: &HashMap<String, ListenerStatus>,
    userspace: bool,
) -> Result<(IpAddr, u16), String> {
    if hosts.is_empty() {
        return Err("no tailnet addresses to match a listener against".into());
    }
    let mut candidates: Vec<(u8, usize, String, SocketAddr, &ListenerStatus, IpAddr)> = Vec::new();
    for (order, host) in hosts.iter().enumerate() {
        let local = if userspace {
            IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)
        } else {
            *host
        };
        for (listen, status) in services {
            if let Some(err) = &status.error {
                if !err.is_empty() {
                    continue;
                }
            }
            let (scheme, rest) = match listen.split_once("://") {
                Some(parts) => parts,
                None => continue,
            };
            if scheme != "tcp" && scheme != "tcp4" && scheme != "tcp6" {
                continue;
            }
            if scheme == "tcp4" && !local.is_ipv4() {
                continue;
            }
            if scheme == "tcp6" && !local.is_ipv6() {
                continue;
            }
            let mut bind_host = rest.to_string();
            if let Some(stripped) = rest.strip_prefix('[') {
                if let Some(end) = stripped.find(']') {
                    bind_host = stripped[..end].to_string();
                }
            } else if let Some(pos) = rest.rfind(':') {
                bind_host = rest[..pos].to_string();
            }
            let rank = if bind_host.is_empty() {
                1
            } else {
                match bind_host.parse::<IpAddr>() {
                    Ok(addr) if addr == local => 2,
                    Ok(addr) if !addr.is_unspecified() => continue,
                    Ok(addr) if addr.is_ipv4() == local.is_ipv4() => 1,
                    Ok(_) if scheme == "tcp" => 0,
                    _ => continue,
                }
            };
            let port = bound_port(&status.lan_addresses);
            if port == 0 {
                continue;
            }
            let endpoint = SocketAddr::new(*host, port);
            candidates.push((rank, order, listen.clone(), endpoint, status, local));
        }
    }
    candidates.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
    let mut index = 0;
    while index < candidates.len() {
        let key = (candidates[index].0, candidates[index].1);
        let mut group = Vec::new();
        while index < candidates.len() && (candidates[index].0, candidates[index].1) == key {
            group.push((
                candidates[index].3,
                candidates[index].4,
                candidates[index].5,
            ));
            index += 1;
        }
        let mut healthy: Vec<SocketAddr> = Vec::new();
        for (endpoint, status, local) in group {
            if key.0 > 0
                || accepts(
                    SocketAddr::new(local, endpoint.port()),
                    &status.lan_addresses,
                )
            {
                if !healthy.contains(&endpoint) {
                    healthy.push(endpoint);
                }
            }
        }
        if healthy.len() > 1 {
            return Err("Syncthing listens on several distinct healthy TCP endpoints for the same tailnet address; keep exactly one TCP listener or bind it explicitly".into());
        }
        if let Some(endpoint) = healthy.into_iter().next() {
            return Ok((endpoint.ip(), endpoint.port()));
        }
    }
    Err("Syncthing has no healthy TCP listener on a wildcard or exact address compatible with the tailnet addresses; enable a TCP listener in the Syncthing connection settings first".into())
}

fn accepts(endpoint: SocketAddr, lan: &[String]) -> bool {
    let timeout = Duration::from_secs(2);
    if lan.iter().any(|a| lan_socket(a) == Some(endpoint))
        || TcpStream::connect_timeout(&endpoint, timeout).is_ok()
    {
        return true;
    }
    let loopback = if endpoint.is_ipv4() {
        IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)
    } else {
        IpAddr::V6(std::net::Ipv6Addr::LOCALHOST)
    };
    TcpStream::connect_timeout(&SocketAddr::new(loopback, endpoint.port()), timeout).is_ok()
}

pub fn generate_invite() -> Result<crate::invite::Invite, String> {
    let client = crate::syncconfig::open_local_syncthing()?;
    let tailscale = crate::tailscale::tailscale_state()?;
    let tail_addrs = crate::tailscale::own_tailscale_addrs(&tailscale)?;
    let status = get_system_status(&client)?;
    let id = crate::invite::canonical_device_id(&status.my_id)
        .map_err(|e| format!("the local Syncthing device ID is not canonical: {}", e))?;
    let (addr, port) = bound_endpoint(
        &tail_addrs,
        &status.connection_service_status,
        tailscale.tun == Some(false),
    )?;
    Ok(crate::invite::Invite {
        id,
        endpoint: std::net::SocketAddr::new(addr, port),
    })
}
