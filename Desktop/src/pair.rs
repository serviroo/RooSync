use serde::Deserialize;
use std::collections::HashMap;
use std::net::IpAddr;

#[derive(Deserialize, Default)]
pub struct SystemStatus {
    #[serde(rename = "myID", default)]
    pub my_id: String,
    #[serde(rename = "connectionServiceStatus", default)]
    pub connection_service_status: HashMap<String, ListenerStatus>,
}

#[derive(Deserialize, Default, Clone)]
pub struct ListenerStatus {
    #[serde(default)]
    pub error: Option<String>,
    #[serde(rename = "lanAddresses", default)]
    pub lan_addresses: Vec<String>,
}

pub fn get_system_status(client: &crate::syncconfig::RestClient) -> Result<SystemStatus, String> {
    let data = client.do_request("GET", "/rest/system/status", None)?;
    serde_json::from_slice(&data).map_err(|e| format!("the Syncthing GUI returned an unexpected system status: {}", e))
}

fn bound_port(lan_addresses: &[String], _host: &IpAddr) -> u16 {
    let mut port: u16 = 0;
    for entry in lan_addresses {
        let rest = entry.splitn(2, "://").nth(1).unwrap_or(entry);
        let port_text = if rest.starts_with('[') {
            rest.rsplit_once(':').map(|(_, p)| p).unwrap_or("")
        } else {
            rest.rsplit_once(':').map(|(_, p)| p).unwrap_or("")
        };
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

pub fn bound_endpoint(hosts: &[IpAddr], services: &HashMap<String, ListenerStatus>) -> Result<(IpAddr, u16), String> {
    if hosts.is_empty() {
        return Err("no tailnet addresses to match a listener against".into());
    }
    for host in hosts {
        let mut candidates: Vec<(u16, bool, String)> = Vec::new();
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
            if scheme == "tcp4" && !host.is_ipv4() {
                continue;
            }
            if scheme == "tcp6" && !host.is_ipv6() {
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
            let mut exact = false;
            let mut wildcard = false;
            if bind_host.is_empty() {
                wildcard = true;
            } else if let Ok(addr) = bind_host.parse::<IpAddr>() {
                exact = addr == *host;
                if addr.is_unspecified() && addr.is_ipv4() == host.is_ipv4() {
                    wildcard = true;
                }
                if addr.is_unspecified() && addr.is_ipv6() && host.is_ipv6() {
                    wildcard = true;
                }
            } else {
                continue;
            }
            if !exact && !wildcard {
                continue;
            }
            let port = bound_port(&status.lan_addresses, host);
            if port == 0 {
                continue;
            }
            candidates.push((port, exact, listen.clone()));
        }
        if candidates.is_empty() {
            continue;
        }
        candidates.sort_by(|a, b| b.1.cmp(&a.1).then(a.2.cmp(&b.2)));
        return Ok((*host, candidates[0].0));
    }
    Err("Syncthing has no healthy TCP listener on a wildcard or exact address compatible with the tailnet addresses; enable a TCP listener in the Syncthing connection settings first".into())
}

pub fn generate_invite() -> Result<crate::invite::Invite, String> {
    let client = crate::syncconfig::open_local_syncthing()?;
    let tailscale = crate::tailscale::tailscale_state()?;
    let tail_addrs = crate::tailscale::own_tailscale_addrs(&tailscale)?;
    let status = get_system_status(&client)?;
    let id = crate::invite::canonical_device_id(&status.my_id)
        .map_err(|e| format!("the local Syncthing device ID is not canonical: {}", e))?;
    let (addr, port) = bound_endpoint(&tail_addrs, &status.connection_service_status)?;
    Ok(crate::invite::Invite {
        id,
        endpoint_v4: Some(addr),
        endpoint_port: port,
        endpoint_is_v6: addr.is_ipv6(),
    })
}
