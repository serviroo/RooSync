use serde::Deserialize;
use std::path::{Path, PathBuf};
use std::process::Command;

pub fn tailscale_binary_candidates() -> Vec<PathBuf> {
    #[cfg(target_os = "macos")]
    return vec![
        "tailscale".into(),
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale".into(),
    ];
    #[cfg(target_os = "windows")]
    {
        let mut out = vec![PathBuf::from("tailscale.exe")];
        for var in ["ProgramFiles", "ProgramFiles(x86)"] {
            if let Some(dir) = crate::syncconfig::env_dir(var) {
                out.push(dir.join("Tailscale").join("tailscale.exe"));
            }
        }
        return out;
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    vec![
        "tailscale".into(),
        "/usr/bin/tailscale".into(),
        "/usr/sbin/tailscale".into(),
        "/usr/local/bin/tailscale".into(),
    ]
}

fn cli(binary: &Path) -> Command {
    let mut command = Command::new(binary);
    if cfg!(target_os = "macos") {
        command.env("TAILSCALE_BE_CLI", "1");
    }
    command
}

#[derive(Deserialize)]
struct Prefs {
    #[serde(rename = "ShieldsUp")]
    shields_up: bool,
}

fn null_default<'de, D, T>(d: D) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    T: serde::Deserialize<'de> + Default,
{
    Ok(Option::<T>::deserialize(d)?.unwrap_or_default())
}

#[derive(Deserialize, Default)]
pub struct TailscaleStatus {
    #[serde(rename = "BackendState", default)]
    pub backend_state: String,
    #[serde(rename = "Self", default, deserialize_with = "null_default")]
    pub self_info: TailscaleSelf,
    #[serde(rename = "TUN", default)]
    pub tun: Option<bool>,
}

#[derive(Deserialize, Default)]
pub struct TailscaleSelf {
    #[serde(rename = "TailscaleIPs", default, deserialize_with = "null_default")]
    pub tailscale_ips: Vec<String>,
}

pub fn tailscale_state() -> Result<TailscaleStatus, String> {
    let binary = crate::syncconfig::find_binary(&tailscale_binary_candidates())
        .map_err(|e| format!("Tailscale is not installed or not on PATH: {}", e))?;
    let output = cli(&binary)
        .args(["status", "--json"])
        .output()
        .map_err(|e| format!("could not query the Tailscale client: {}", e))?;
    if !output.status.success() {
        return Err(format!(
            "could not query the Tailscale client: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let status: TailscaleStatus = serde_json::from_slice(&output.stdout)
        .map_err(|e| format!("the Tailscale client returned an unexpected status: {}", e))?;
    if status.backend_state == "Running" {
        let prefs = cli(&binary)
            .args(["debug", "prefs"])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .and_then(|o| serde_json::from_slice::<Prefs>(&o.stdout).ok())
            .ok_or("could not read the Tailscale incoming connections setting")?;
        if prefs.shields_up {
            return Err(
                "Tailscale is blocking incoming connections on this device. Turn on Allow incoming connections before creating an invite.".into(),
            );
        }
    }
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
