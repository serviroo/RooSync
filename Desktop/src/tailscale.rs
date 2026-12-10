use serde::Deserialize;
use std::process::Command;

pub fn tailscale_binary_candidates() -> Vec<String> {
    #[cfg(target_os = "macos")]
    return vec![
        "tailscale".into(),
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale".into(),
    ];
    #[cfg(target_os = "windows")]
    return vec![
        "tailscale.exe".into(),
        "C:\\Program Files\\Tailscale\\tailscale.exe".into(),
        "C:\\Program Files (x86)\\Tailscale\\tailscale.exe".into(),
    ];
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    vec![
        "tailscale".into(),
        "/usr/bin/tailscale".into(),
        "/usr/sbin/tailscale".into(),
        "/usr/local/bin/tailscale".into(),
    ]
}

#[derive(Debug, Deserialize, Default, Clone)]
pub struct TailscalePeer {
    #[serde(rename = "HostName", default)]
    pub host_name: String,
    #[serde(rename = "DNSName", default)]
    pub dns_name: String,
    #[serde(rename = "TailscaleIPs", default, deserialize_with = "null_default")]
    pub tailscale_ips: Vec<String>,
    #[serde(rename = "Online", default)]
    pub online: bool,
    #[serde(rename = "ShareeNode", default, deserialize_with = "null_default")]
    pub sharee_node: bool,
}

fn null_default<'de, D, T>(d: D) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    T: serde::Deserialize<'de> + Default,
{
    Ok(Option::<T>::deserialize(d)?.unwrap_or_default())
}


#[derive(Debug, Deserialize, Default, Clone)]
pub struct TailscaleStatus {
    #[serde(rename = "BackendState", default)]
    pub backend_state: String,
    #[serde(rename = "Self", default, deserialize_with = "null_default")]
    pub self_info: TailscaleSelf,
    #[serde(rename = "Peer", default, deserialize_with = "null_default")]
    pub peers: std::collections::HashMap<String, TailscalePeer>,
}

#[derive(Debug, Deserialize, Default, Clone)]
pub struct TailscaleSelf {
    #[serde(rename = "TailscaleIPs", default, deserialize_with = "null_default")]
    pub tailscale_ips: Vec<String>,
}

pub fn tailscale_missing(err: &str) -> bool {
    err.contains("Tailscale is not installed")
}

pub fn tailscale_state() -> Result<TailscaleStatus, String> {
    let binary = crate::syncconfig::find_binary(&tailscale_binary_candidates())
        .map_err(|e| format!("Tailscale is not installed or not on PATH: {}", e))?;
    let output = Command::new(&binary)
        .args(["status", "--json"])
        .output()
        .map_err(|e| format!("could not query the Tailscale client: {}", e))?;
    if !output.status.success() {
        return Err(format!(
            "could not query the Tailscale client: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let mut status: TailscaleStatus = serde_json::from_slice(&output.stdout)
        .map_err(|e| format!("the Tailscale client returned an unexpected status: {}", e))?;
    status.peers.retain(|_, peer| !peer.sharee_node);
    Ok(status)
}

pub fn own_tailscale_addrs(status: &TailscaleStatus) -> Result<Vec<std::net::IpAddr>, String> {
    if status.backend_state != "Running" {
        return Err(format!(
            "Tailscale is not connected (state {:?}); open the Tailscale app and connect to your tailnet first",
            status.backend_state
        ));
    }
    let mut v4: Option<std::net::IpAddr> = None;
    let mut v6: Option<std::net::IpAddr> = None;
    for raw in &status.self_info.tailscale_ips {
        let addr: std::net::IpAddr = match raw.parse() {
            Ok(a) => a,
            Err(_) => continue,
        };
        if crate::invite::valid_node_addr(&addr).is_err() {
            continue;
        }
        if addr.is_ipv4() && v4.is_none() {
            v4 = Some(addr);
        }
        if addr.is_ipv6() && v6.is_none() {
            v6 = Some(addr);
        }
    }
    let mut out = Vec::new();
    if let Some(a) = v4 {
        out.push(a);
    }
    if let Some(a) = v6 {
        out.push(a);
    }
    if out.is_empty() {
        return Err(format!(
            "Tailscale did not report a usable tailnet address (got {})",
            status.self_info.tailscale_ips.join(", ")
        ));
    }
    Ok(out)
}

pub fn own_tailscale_addr(status: &TailscaleStatus) -> Result<std::net::IpAddr, String> {
    let addrs = own_tailscale_addrs(status)?;
    Ok(addrs[0])
}

pub fn tailscale_download_url() -> &'static str {
    #[cfg(target_os = "macos")]
    return "https://tailscale.com/download/mac";
    #[cfg(target_os = "windows")]
    return "https://tailscale.com/download/windows";
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    "https://tailscale.com/download/linux"
}

pub fn tailscale_ready() -> bool {
    match tailscale_state() {
        Ok(status) => status.backend_state == "Running",
        Err(_) => false,
    }
}

pub fn open_url(url: &str) -> Result<(), String> {
    #[cfg(target_os = "macos")]
    let result = Command::new("open").arg(url).spawn();
    #[cfg(target_os = "windows")]
    let result = Command::new("rundll32")
        .args(["url.dll,FileProtocolHandler", url])
        .spawn();
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    let result = Command::new("xdg-open").arg(url).spawn();
    result.map(|_| ()).map_err(|e| format!("could not open the browser: {}", e))
}
