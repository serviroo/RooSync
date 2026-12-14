use chrono::{Local, Timelike};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::Path;

#[derive(Debug, Serialize, Deserialize, Clone, Copy)]
pub struct NetworkBeforeLanOnly {
    #[serde(rename = "globalAnnounceEnabled")]
    pub global_announce_enabled: bool,
    #[serde(rename = "relaysEnabled")]
    pub relays_enabled: bool,
    #[serde(rename = "natEnabled")]
    pub nat_enabled: bool,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
pub struct PersistedSettings {
    #[serde(rename = "scheduleEnabled", default)]
    pub schedule_enabled: bool,
    #[serde(rename = "windowStartMinutes", default = "default_start")]
    pub window_start_minutes: i64,
    #[serde(rename = "windowEndMinutes", default = "default_end")]
    pub window_end_minutes: i64,
    #[serde(rename = "waitForPower", default)]
    pub wait_for_power: bool,
    #[serde(rename = "policyPausedFolders", default)]
    pub policy_paused_folders: Vec<String>,
    #[serde(rename = "lanOnly", default)]
    pub lan_only: bool,
    #[serde(rename = "originalNetworks", default)]
    pub original_networks: HashMap<String, Vec<String>>,
    #[serde(rename = "networkBeforeLanOnly", default, skip_serializing_if = "Option::is_none")]
    pub network_before_lan_only: Option<NetworkBeforeLanOnly>,
    #[serde(rename = "connectionMetered", default, skip_serializing_if = "Option::is_none")]
    pub connection_metered: Option<bool>,
}

fn default_start() -> i64 {
    23 * 60
}
fn default_end() -> i64 {
    7 * 60
}

impl Default for PersistedSettings {
    fn default() -> Self {
        PersistedSettings {
            schedule_enabled: false,
            window_start_minutes: 23 * 60,
            window_end_minutes: 7 * 60,
            wait_for_power: false,
            policy_paused_folders: Vec::new(),
            lan_only: false,
            original_networks: HashMap::new(),
            network_before_lan_only: None,
            connection_metered: None,
        }
    }
}

pub fn settings_path() -> Result<String, String> {
    let dir = crate::engine::state_dir()?;
    Ok(format!("{}/settings.json", dir))
}

fn lock_path() -> Result<String, String> {
    let dir = crate::engine::state_dir()?;
    Ok(format!("{}/settings.lock", dir))
}

pub fn with_lock<T>(f: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    let path = lock_path()?;
    let mut lock = fd_lock::RwLock::new(std::fs::OpenOptions::new().create(true).write(true).open(&path).map_err(|e| e.to_string())?);
    let _guard = lock.write().map_err(|e| e.to_string())?;
    f()
}

pub fn load_settings() -> Result<PersistedSettings, String> {
    with_lock(|| {
        let path = settings_path()?;
        let data = match std::fs::read_to_string(&path) {
            Ok(d) => d,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(PersistedSettings::default()),
            Err(e) => return Err(e.to_string()),
        };
        serde_json::from_str(&data).map_err(|e| format!("the RooSync settings file is unreadable: {}", e))
    })
}

pub fn mutate_settings(mutate: impl FnOnce(&mut PersistedSettings)) -> Result<PersistedSettings, String> {
    with_lock(|| {
        let path = settings_path()?;
        let mut settings = match std::fs::read_to_string(&path) {
            Ok(data) => serde_json::from_str(&data)
                .map_err(|e| format!("the RooSync settings file is unreadable: {}", e))?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => PersistedSettings::default(),
            Err(e) => return Err(e.to_string()),
        };
        mutate(&mut settings);
        let out = serde_json::to_string_pretty(&settings).map_err(|e| e.to_string())?;
        let dir = Path::new(&path).parent().ok_or("no settings directory")?;
        let tmp = dir.join(format!("settings-{}.tmp", std::process::id()));
        std::fs::write(&tmp, &out).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
        }
        std::fs::rename(&tmp, &path).map_err(|e| e.to_string())?;
        Ok(settings)
    })
}

pub fn minutes_of_day_now() -> i64 {
    i64::from(Local::now().num_seconds_from_midnight() / 60)
}

pub fn outside_sync_window(settings: &PersistedSettings) -> bool {
    if !settings.schedule_enabled {
        return false;
    }
    let start = settings.window_start_minutes;
    let end = settings.window_end_minutes;
    if start == end {
        return false;
    }
    let minutes = minutes_of_day_now();
    if start < end {
        minutes < start || minutes >= end
    } else {
        minutes >= end && minutes < start
    }
}

pub fn clock12(minutes: i64) -> String {
    let hour = minutes / 60;
    let minute = minutes % 60;
    let period = if hour >= 12 { "PM" } else { "AM" };
    let mut hour12 = hour % 12;
    if hour12 == 0 {
        hour12 = 12;
    }
    format!("{}:{:02} {}", hour12, minute, period)
}

pub fn is_policy_restricted(settings: &PersistedSettings) -> bool {
    if outside_sync_window(settings) {
        return true;
    }
    if settings.wait_for_power && crate::power::on_battery() {
        return true;
    }
    false
}

pub fn policy_pause_reason(settings: &PersistedSettings) -> String {
    if outside_sync_window(settings) {
        return format!("Paused until {}", clock12(settings.window_start_minutes));
    }
    if settings.wait_for_power && crate::power::on_battery() {
        return "Waiting to be plugged in".into();
    }
    String::new()
}
