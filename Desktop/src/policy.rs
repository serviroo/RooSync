use serde::Deserialize;
use std::collections::{HashMap, HashSet};

pub fn pause_folder(client: &crate::syncconfig::RestClient, id: &str, paused: bool) -> Result<(), String> {
    let body = serde_json::json!({"folder": id, "paused": paused}).to_string();
    client.do_request("POST", "/rest/roosync/v1/pause", Some(body.as_bytes()))?;
    Ok(())
}

#[derive(Deserialize)]
struct FolderConfigEntry {
    id: String,
    paused: bool,
}

pub fn apply_power_policy(client: &crate::syncconfig::RestClient) -> Result<(), String> {
    let settings = crate::settings::load_settings()?;
    if !settings.schedule_enabled && !settings.wait_for_power && settings.policy_paused_folders.is_empty() {
        return Ok(());
    }
    let data = client.do_request("GET", "/rest/config/folders", None)?;
    let folders: Vec<FolderConfigEntry> = serde_json::from_slice(&data)
        .map_err(|e| format!("the Syncthing GUI returned an unexpected folder list: {}", e))?;
    let restricted = crate::settings::is_policy_restricted(&settings);
    let mut policy_paused: HashSet<String> = settings.policy_paused_folders.iter().cloned().collect();
    let mut changed = false;
    if restricted {
        for folder in &folders {
            if folder.paused || policy_paused.contains(&folder.id) {
                continue;
            }
            pause_folder(client, &folder.id, true)?;
            policy_paused.insert(folder.id.clone());
            changed = true;
        }
    } else {
        let existing: HashSet<String> = folders.iter().map(|f| f.id.clone()).collect();
        for folder in &folders {
            if !policy_paused.contains(&folder.id) || !folder.paused {
                continue;
            }
            pause_folder(client, &folder.id, false)?;
            policy_paused.remove(&folder.id);
            changed = true;
        }
        let stale: Vec<String> = policy_paused.iter().filter(|id| !existing.contains(*id)).cloned().collect();
        for id in stale {
            policy_paused.remove(&id);
            changed = true;
        }
    }
    if !changed {
        let current: HashSet<String> = folders.iter().map(|f| f.id.clone()).collect();
        let stale: Vec<String> = policy_paused.iter().filter(|id| !current.contains(*id)).cloned().collect();
        if stale.is_empty() {
            return Ok(());
        }
        for id in stale {
            policy_paused.remove(&id);
        }
    }
    let list: Vec<String> = policy_paused.iter().cloned().collect();
    crate::settings::mutate_settings(|settings| {
        settings.policy_paused_folders = list;
    })?;
    Ok(())
}

#[derive(Deserialize, Default)]
pub struct OptionsConfig {
    #[serde(rename = "localAnnounceEnabled", default)]
    pub local_announce_enabled: bool,
    #[serde(rename = "globalAnnounceEnabled", default)]
    pub global_announce_enabled: bool,
    #[serde(rename = "relaysEnabled", default)]
    pub relays_enabled: bool,
    #[serde(rename = "natEnabled", default)]
    pub nat_enabled: bool,
    #[serde(rename = "maxSendKbps", default)]
    pub max_send_kbps: i64,
    #[serde(rename = "maxRecvKbps", default)]
    pub max_recv_kbps: i64,
}

pub fn fetch_options(client: &crate::syncconfig::RestClient) -> Result<OptionsConfig, String> {
    let data = client.do_request("GET", "/rest/config/options", None)?;
    serde_json::from_slice(&data).map_err(|e| format!("the Syncthing GUI returned unexpected options: {}", e))
}

pub fn patch_options(client: &crate::syncconfig::RestClient, patch: serde_json::Value) -> Result<(), String> {
    let body = patch.to_string();
    client.do_request("PATCH", "/rest/config/options", Some(body.as_bytes()))?;
    Ok(())
}

#[derive(Deserialize)]
struct DeviceNetworksEntry {
    #[serde(rename = "deviceID")]
    device_id: String,
    #[serde(rename = "allowedNetworks", default)]
    allowed_networks: Vec<String>,
}

pub fn canonical_of(raw: &str) -> String {
    crate::invite::canonical_device_id(raw).unwrap_or_default()
}

pub fn device_config_path(id: &str) -> String {
    format!("/rest/config/devices/{}", id.replace('%', "%25"))
}

fn same_networks(a: &[String], b: &[String]) -> bool {
    a == b
}

pub fn apply_lan_restriction(client: &crate::syncconfig::RestClient, enabled: bool) -> Result<(), String> {
    with_lan_lock(|| {
        let data = client.do_request("GET", "/rest/config/devices", None)?;
        let devices: Vec<DeviceNetworksEntry> = serde_json::from_slice(&data).map_err(|e| e.to_string())?;
        let settings = crate::settings::load_settings()?;
        let mut originals = settings.original_networks.clone();
        if enabled {
            let snapshot = match settings.network_before_lan_only {
                Some(existing) => existing,
                None => {
                    let opts = fetch_options(client)?;
                    crate::settings::NetworkBeforeLanOnly {
                        global_announce_enabled: opts.global_announce_enabled,
                        relays_enabled: opts.relays_enabled,
                        nat_enabled: opts.nat_enabled,
                    }
                }
            };
            let mut device_ids: HashSet<String> = HashSet::new();
            for device in &devices {
                let canonical = canonical_of(&device.device_id);
                if canonical.is_empty() {
                    continue;
                }
                device_ids.insert(canonical.clone());
                originals.entry(canonical).or_insert_with(|| device.allowed_networks.clone());
            }
            crate::settings::mutate_settings(|settings| {
                settings.lan_only = true;
                if settings.network_before_lan_only.is_none() {
                    settings.network_before_lan_only = Some(snapshot);
                }
                settings.original_networks = originals.clone();
            })?;
            let mut first_error: Option<String> = None;
            for device in &devices {
                let canonical = canonical_of(&device.device_id);
                if canonical.is_empty() {
                    continue;
                }
                let intended = originals[&canonical].clone();
                let restricted = crate::invite::intersect_for_lan_only(&intended)?;
                if !same_networks(&device.allowed_networks, &restricted) {
                    let body = serde_json::json!({"allowedNetworks": restricted}).to_string();
                    if let Err(e) = client.do_request("PATCH", &device_config_path(&canonical), Some(body.as_bytes())) {
                        if first_error.is_none() {
                            first_error = Some(e);
                        }
                    }
                }
            }
            if let Err(e) = patch_options(client, serde_json::json!({
                "globalAnnounceEnabled": false,
                "relaysEnabled": false,
                "natEnabled": false,
            })) {
                if first_error.is_none() {
                    first_error = Some(e);
                }
            }
            match first_error {
                Some(e) => Err(e),
                None => Ok(()),
            }
        } else {
            crate::settings::mutate_settings(|settings| {
                settings.lan_only = false;
            })?;
            let mut first_error: Option<String> = None;
            let mut device_ids: HashSet<String> = HashSet::new();
            for device in &devices {
                let canonical = canonical_of(&device.device_id);
                if canonical.is_empty() {
                    continue;
                }
                device_ids.insert(canonical.clone());
                if let Some(previous) = originals.get(&canonical).cloned() {
                    if !same_networks(&device.allowed_networks, &previous) {
                        let body = serde_json::json!({"allowedNetworks": previous}).to_string();
                        match client.do_request("PATCH", &device_config_path(&canonical), Some(body.as_bytes())) {
                            Ok(_) => {
                                originals.remove(&canonical);
                            }
                            Err(e) => {
                                if first_error.is_none() {
                                    first_error = Some(e);
                                }
                                continue;
                            }
                        }
                    } else {
                        originals.remove(&canonical);
                    }
                }
            }
            let keys: Vec<String> = originals.keys().cloned().collect();
            for key in keys {
                if !device_ids.contains(&key) {
                    originals.remove(&key);
                }
            }
            let snapshot = settings.network_before_lan_only;
            let mut cleared = false;
            if let Some(snapshot) = snapshot {
                match patch_options(client, serde_json::json!({
                    "globalAnnounceEnabled": snapshot.global_announce_enabled,
                    "relaysEnabled": snapshot.relays_enabled,
                    "natEnabled": snapshot.nat_enabled,
                })) {
                    Ok(()) => {
                        cleared = true;
                    }
                    Err(e) => {
                        if first_error.is_none() {
                            first_error = Some(e);
                        }
                    }
                }
            }
            crate::settings::mutate_settings(|settings| {
                settings.original_networks = originals.clone();
                if cleared {
                    settings.network_before_lan_only = None;
                }
            })?;
            match first_error {
                Some(e) => Err(e),
                None => Ok(()),
            }
        }
    })
}

fn lan_lock_path() -> Result<String, String> {
    let dir = crate::engine::state_dir()?;
    Ok(format!("{}/lan.lock", dir))
}

pub fn with_lan_lock<T>(f: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    let path = lan_lock_path()?;
    let mut lock = fd_lock::RwLock::new(std::fs::OpenOptions::new().create(true).write(true).open(&path).map_err(|e| e.to_string())?);
    let _guard = lock.write().map_err(|e| e.to_string())?;
    f()
}

pub fn restrict_new_devices(client: &crate::syncconfig::RestClient) -> Result<(), String> {
    if !crate::settings::load_settings()?.lan_only {
        return Ok(());
    }
    with_lan_lock(|| restrict_new_devices_inner(client))
}

fn restrict_new_devices_inner(client: &crate::syncconfig::RestClient) -> Result<(), String> {
    let settings = crate::settings::load_settings()?;
    if !settings.lan_only {
        return Ok(());
    }
    let data = client.do_request("GET", "/rest/config/devices", None)?;
    let devices: Vec<DeviceNetworksEntry> = serde_json::from_slice(&data).map_err(|e| e.to_string())?;
    for device in &devices {
        let canonical = canonical_of(&device.device_id);
        if canonical.is_empty() {
            continue;
        }
        if let Some(original) = settings.original_networks.get(&canonical) {
            let target = crate::invite::intersect_for_lan_only(original)?;
            if same_networks(&device.allowed_networks, &target) {
                continue;
            }
            if same_networks(&device.allowed_networks, original) {
                let body = serde_json::json!({"allowedNetworks": target}).to_string();
                client.do_request("PATCH", &device_config_path(&canonical), Some(body.as_bytes()))?;
            }
            continue;
        }
        let restricted = crate::invite::intersect_for_lan_only(&device.allowed_networks)?;
        if same_networks(&device.allowed_networks, &restricted) {
            continue;
        }
        let original = device.allowed_networks.clone();
        let canon = canonical.clone();
        crate::settings::mutate_settings(|settings| {
            settings.original_networks.entry(canon).or_insert(original);
        })?;
        let body = serde_json::json!({"allowedNetworks": restricted}).to_string();
        client.do_request("PATCH", &device_config_path(&canonical), Some(body.as_bytes()))?;
    }
    Ok(())
}

pub type NetworkMap = HashMap<String, Vec<String>>;
