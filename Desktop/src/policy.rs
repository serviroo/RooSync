use serde::Deserialize;
use crate::pair::{canonical_of, device_config_path};
use std::collections::HashSet;

pub fn pause_folder(client: &crate::syncconfig::RestClient, id: &str, paused: bool) -> Result<(), String> {
    let body = serde_json::json!({"folder": id, "paused": paused}).to_string();
    let Err(e) = client.do_request("POST", "/rest/roosync/v1/pause", Some(body.as_bytes())) else {
        return Ok(());
    };
    match fetch_folders(client) {
        Ok(folders) if folders.iter().any(|f| f.id == id && f.paused == paused) => Ok(()),
        _ => Err(e),
    }
}

pub fn pause_folder_by_hand(client: &crate::syncconfig::RestClient, id: &str, paused: bool) -> Result<(), String> {
    with_policy_lock(|| {
        pause_folder(client, id, paused)?;
        crate::settings::mutate_settings(|s| s.policy_paused_folders.retain(|f| f != id))?;
        Ok(())
    })
}

#[derive(Deserialize)]
struct FolderConfigEntry {
    id: String,
    paused: bool,
}

fn fetch_folders(client: &crate::syncconfig::RestClient) -> Result<Vec<FolderConfigEntry>, String> {
    let data = client.do_request("GET", "/rest/config/folders", None)?;
    serde_json::from_slice(&data).map_err(|e| format!("the Syncthing GUI returned an unexpected folder list: {}", e))
}

fn with_policy_lock<T>(f: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    crate::settings::with_lock_file("policy.lock", f)
}

pub fn apply_power_policy(client: &crate::syncconfig::RestClient) -> Result<(), String> {
    with_policy_lock(|| apply_power_policy_inner(client))
}

fn apply_power_policy_inner(client: &crate::syncconfig::RestClient) -> Result<(), String> {
    let settings = crate::settings::load_settings()?;
    if !settings.schedule_enabled && !settings.wait_for_power && settings.policy_paused_folders.is_empty() {
        return Ok(());
    }
    let folders = fetch_folders(client)?;
    let restricted = crate::settings::is_policy_restricted(&settings);
    let mut policy_paused: HashSet<String> = settings.policy_paused_folders.iter().cloned().collect();
    let mut changed = false;
    let mut outcome = Ok(());
    if restricted {
        let running: Vec<String> = folders.iter().filter(|f| !f.paused).map(|f| f.id.clone()).collect();
        if !running.iter().all(|id| policy_paused.contains(id)) {
            policy_paused.extend(running.iter().cloned());
            crate::settings::mutate_settings(|settings| {
                settings.policy_paused_folders = policy_paused.iter().cloned().collect();
            })?;
        }
        for id in &running {
            if let Err(e) = pause_folder(client, id, true) {
                outcome = Err(e);
                break;
            }
        }
    } else {
        for folder in &folders {
            if !policy_paused.contains(&folder.id) {
                continue;
            }
            if folder.paused {
                if let Err(e) = pause_folder(client, &folder.id, false) {
                    outcome = Err(e);
                    break;
                }
            }
            policy_paused.remove(&folder.id);
            changed = true;
        }
    }
    let tracked = policy_paused.len();
    policy_paused.retain(|id| folders.iter().any(|f| &f.id == id));
    if !changed && policy_paused.len() == tracked {
        return outcome;
    }
    crate::settings::mutate_settings(|settings| {
        settings.policy_paused_folders = policy_paused.into_iter().collect();
    })?;
    outcome
}

#[derive(Clone, Debug, Default, Deserialize)]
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
                if device.allowed_networks != restricted {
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
                    if device.allowed_networks != previous {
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

pub fn with_lan_lock<T>(f: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    crate::settings::with_lock_file("lan.lock", f)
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
            if device.allowed_networks == target {
                continue;
            }
            if &device.allowed_networks == original {
                let body = serde_json::json!({"allowedNetworks": target}).to_string();
                client.do_request("PATCH", &device_config_path(&canonical), Some(body.as_bytes()))?;
            }
            continue;
        }
        let restricted = crate::invite::intersect_for_lan_only(&device.allowed_networks)?;
        if device.allowed_networks == restricted {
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;
    use std::io::{BufRead, BufReader, Read, Write};
    use std::sync::{Arc, Mutex};

    #[test]
    fn only_folders_the_schedule_paused_are_resumed() {
        let dir = std::env::temp_dir().join(format!("roosync-policy-{}", std::process::id()));
        std::env::set_var("ROOSYNC_STATE_DIR", &dir);
        let folders = Arc::new(Mutex::new(BTreeMap::from([("ok", false), ("reply lost", false), ("user", false)])));
        let refused = Arc::new(Mutex::new("user"));
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap().to_string();
        let (state, refuse) = (folders.clone(), refused.clone());
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let mut reader = BufReader::new(stream.unwrap());
                let head: Vec<String> = reader.by_ref().lines().map(|l| l.unwrap()).take_while(|l| !l.is_empty()).collect();
                let length = head.iter().find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length: ")?.parse().ok()).unwrap_or(0);
                let mut body = vec![0; length];
                reader.read_exact(&mut body).unwrap();
                let mut folders = state.lock().unwrap();
                let mut status = "200 OK";
                if head[0].starts_with("POST") {
                    let request: serde_json::Value = serde_json::from_slice(&body).unwrap();
                    if request["folder"] == *refuse.lock().unwrap() {
                        status = "500 Refused";
                    } else {
                        *folders.get_mut(request["folder"].as_str().unwrap()).unwrap() = request["paused"].as_bool().unwrap();
                        if request["folder"] == "reply lost" {
                            continue;
                        }
                    }
                }
                let list: Vec<_> = folders.iter().map(|(id, paused)| serde_json::json!({"id": id, "paused": paused})).collect();
                let list = serde_json::to_string(&list).unwrap();
                write!(reader.get_mut(), "HTTP/1.1 {status}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{list}", list.len()).unwrap();
            }
        });
        let client = crate::syncconfig::new_rest_client(&crate::syncconfig::GuiConfig { address, api_key: "key".into(), tls: false, config_dir: dir.clone() }).unwrap();
        let now = crate::settings::minutes_of_day_now();
        crate::settings::mutate_settings(|s| {
            s.schedule_enabled = true;
            s.window_start_minutes = (now + 60) % 1440;
            s.window_end_minutes = (now + 120) % 1440;
        })
        .unwrap();

        assert!(apply_power_policy(&client).is_err());
        *refused.lock().unwrap() = "";
        pause_folder_by_hand(&client, "user", true).unwrap();
        assert_eq!(folders.lock().unwrap().values().filter(|paused| **paused).count(), 3);

        crate::settings::mutate_settings(|s| s.schedule_enabled = false).unwrap();
        apply_power_policy(&client).unwrap();
        assert_eq!(*folders.lock().unwrap(), BTreeMap::from([("ok", false), ("reply lost", false), ("user", true)]));
        assert!(crate::settings::load_settings().unwrap().policy_paused_folders.is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
