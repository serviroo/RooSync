use std::collections::HashMap;

pub fn relative_past(now: i64, then: i64) -> String {
    let seconds = now - then;
    if seconds < 45 {
        return "just now".into();
    }
    let mut minutes = seconds / 60;
    if minutes < 1 {
        minutes = 1;
    }
    if minutes < 60 {
        if minutes == 1 {
            return "1 minute ago".into();
        }
        return format!("{} minutes ago", minutes);
    }
    let hours = minutes / 60;
    if hours < 24 {
        if hours == 1 {
            return "1 hour ago".into();
        }
        return format!("{} hours ago", hours);
    }
    let days = hours / 24;
    if days == 1 {
        return "1 day ago".into();
    }
    format!("{} days ago", days)
}

pub fn device_presence(device_id: &str, connected: &HashMap<String, bool>, last_seen: &HashMap<String, i64>, now: i64) -> String {
    if connected.get(device_id).copied().unwrap_or(false) {
        return "Connected".into();
    }
    if let Some(seen) = last_seen.get(device_id) {
        return format!("Last seen {}", relative_past(now, *seen));
    }
    "Never connected".into()
}

#[derive(Clone, Debug, Default)]
pub struct FolderStatus {
    pub state: String,
    pub need_files: i64,
    pub need_bytes: i64,
    pub pull_errors: i64,
    pub state_changed: String,
    pub global_bytes: i64,
    pub in_sync_bytes: i64,
    pub sequence: i64,
}

impl FolderStatus {
    pub fn fraction_complete(&self) -> f32 {
        if self.global_bytes <= 0 {
            return 1.0;
        }
        (self.in_sync_bytes as f64 / self.global_bytes as f64).clamp(0.0, 1.0) as f32
    }

    pub fn percent_complete(&self) -> i64 {
        (f64::from(self.fraction_complete()) * 100.0).round() as i64
    }

    pub fn syncing(&self) -> bool {
        matches!(self.state.as_str(), "syncing" | "scanning" | "sync-waiting" | "cleaning")
    }

    pub fn summary(&self) -> String {
        if self.pull_errors > 0 || self.state == "error" {
            return "Error".into();
        }
        if self.state == "stopped" || self.state == "unavailable" {
            return "Stopped".into();
        }
        if self.state == "paused" {
            return "Paused".into();
        }
        if self.need_bytes > 0 || self.syncing() {
            return "Syncing".into();
        }
        if self.state == "idle" {
            return "Up to date".into();
        }
        if self.state.is_empty() {
            return "Unknown".into();
        }
        let mut chars = self.state.chars();
        let first = chars.next().unwrap().to_uppercase().collect::<String>();
        format!("{}{}", first, chars.as_str())
    }
}

pub fn fetch_folder_status(client: &crate::syncconfig::RestClient, folder_id: &str) -> Result<FolderStatus, String> {
    let data = client.do_request("GET", &format!("/rest/db/status?folder={}", url_escape(folder_id)), None)?;
    let value: serde_json::Value = serde_json::from_slice(&data)
        .map_err(|_| "the Syncthing GUI returned an unexpected folder status".to_string())?;
    Ok(folder_status_from_json(&value))
}

pub fn folder_status_from_json(value: &serde_json::Value) -> FolderStatus {
    FolderStatus {
        state: value.get("state").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        need_files: value.get("needFiles").and_then(|v| v.as_i64()).unwrap_or(0),
        need_bytes: value.get("needBytes").and_then(|v| v.as_i64()).unwrap_or(0),
        pull_errors: value.get("pullErrors").and_then(|v| v.as_i64()).unwrap_or(0),
        state_changed: value.get("stateChanged").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        global_bytes: value.get("globalBytes").and_then(|v| v.as_i64()).unwrap_or(0),
        in_sync_bytes: value.get("inSyncBytes").and_then(|v| v.as_i64()).unwrap_or(0),
        sequence: value.get("sequence").and_then(|v| v.as_i64()).unwrap_or(0),
    }
}

pub fn format_bytes(bytes: i64) -> String {
    let units = ["B", "KiB", "MiB", "GiB", "TiB"];
    let negative = bytes < 0;
    let mut value = bytes.unsigned_abs() as f64;
    let mut unit = 0;
    while value >= 1024.0 && unit < units.len() - 1 {
        value /= 1024.0;
        unit += 1;
    }
    let sign = if negative { "-" } else { "" };
    if unit == 0 {
        return format!("{}{} {}", sign, value as u64, units[unit]);
    }
    format!("{}{:.1} {}", sign, value, units[unit])
}

pub fn format_rate(bytes_per_sec: f64) -> String {
    format!("{}/s", format_bytes(bytes_per_sec.max(0.0) as i64))
}

pub fn device_presence_with_type(device_id: &str, connected: &HashMap<String, bool>, conn_types: &HashMap<String, String>, last_seen: &HashMap<String, i64>, now: i64) -> String {
    if connected.get(device_id).copied().unwrap_or(false) {
        let conn_type = conn_types.get(device_id).map(|t| t.to_ascii_lowercase()).unwrap_or_default();
        if conn_type.contains("relay") {
            return "Connected · Relay".into();
        }
        if conn_type.contains("tcp") || conn_type.contains("quic") {
            return "Connected · Direct".into();
        }
        return "Connected".into();
    }
    if let Some(seen) = last_seen.get(device_id) {
        return format!("Last seen {}", relative_past(now, *seen));
    }
    "Never connected".into()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConflictFile {
    pub path: String,
    pub name: String,
}

fn conflict_token_len(name: &str) -> Option<(usize, usize)> {
    if name.starts_with(".syncthing.") || name.starts_with("~syncthing~") {
        return None;
    }
    let start = name.rfind(".sync-conflict-")?;
    let bytes = name.as_bytes();
    let mut pos = start + ".sync-conflict-".len();
    if pos + 8 > bytes.len() || !bytes[pos..pos + 8].iter().all(|b| b.is_ascii_digit()) {
        return None;
    }
    pos += 8;
    if pos >= bytes.len() || bytes[pos] != b'-' {
        return None;
    }
    pos += 1;
    if pos + 6 > bytes.len() || !bytes[pos..pos + 6].iter().all(|b| b.is_ascii_digit()) {
        return None;
    }
    pos += 6;
    if pos == bytes.len() || bytes[pos] == b'.' {
        return Some((start, pos));
    }
    if bytes[pos] != b'-' {
        return None;
    }
    let mut end = pos + 1;
    while end < bytes.len() && bytes[end] != b'.' && bytes[end] != b'/' {
        end += 1;
    }
    if end == pos + 1 {
        return None;
    }
    if end < bytes.len() && bytes[end] == b'/' {
        return None;
    }
    Some((start, end))
}

pub fn scan_conflicts(folder_path: &str) -> Vec<ConflictFile> {
    let mut out = Vec::new();
    let mut stack = vec![std::path::PathBuf::from(folder_path)];
    while let Some(dir) = stack.pop() {
        let entries = match std::fs::read_dir(&dir) {
            Ok(e) => e,
            Err(_) => continue,
        };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if name == ".stversions" || name == ".stfolder" || name == ".stignore" {
                continue;
            }
            let path = entry.path();
            let file_type = match entry.file_type() {
                Ok(t) => t,
                Err(_) => continue,
            };
            if file_type.is_symlink() {
                continue;
            }
            if file_type.is_dir() {
                stack.push(path);
                continue;
            }
            if !file_type.is_file() {
                continue;
            }
            if conflict_token_len(&name).is_some() {
                out.push(ConflictFile {
                    path: path.to_string_lossy().to_string(),
                    name,
                });
            }
        }
    }
    out.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    out
}

pub fn resolve_conflict(folder_path: &str, conflict_path: &str, keep: bool) -> Result<(), String> {
    let path = std::path::Path::new(conflict_path);
    let name = path.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
    let Some((token_start, token_end)) = conflict_token_len(&name) else {
        return Err("the file is not a sync conflict copy".into());
    };
    let meta = std::fs::symlink_metadata(path).map_err(|e| format!("could not inspect the conflict copy: {}", e))?;
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return Err("the conflict copy is not a regular file".into());
    }
    let folder_canon = std::fs::canonicalize(folder_path).map_err(|e| format!("could not resolve the folder path: {}", e))?;
    let file_canon = std::fs::canonicalize(path).map_err(|e| format!("could not resolve the conflict copy path: {}", e))?;
    if !file_canon.starts_with(&folder_canon) || file_canon == folder_canon {
        return Err("the conflict copy is outside its folder".into());
    }
    if !keep {
        return std::fs::remove_file(path).map_err(|e| format!("could not remove the conflict copy: {}", e));
    }
    let stem = &name[..token_start];
    let ext = &name[token_end..];
    let parent = path.parent().ok_or("the conflict copy has no parent directory")?;
    let mut suffix = " (conflict copy)".to_string();
    let mut counter = 2;
    loop {
        let candidate = parent.join(format!("{}{}{}", stem, suffix, ext));
        if !candidate.exists() {
            return std::fs::rename(path, &candidate).map_err(|e| format!("could not keep the conflict copy: {}", e));
        }
        suffix = format!(" (conflict copy {})", counter);
        counter += 1;
        if counter > 100 {
            return Err("too many existing conflict copies to pick a new name".into());
        }
    }
}

pub fn url_escape(raw: &str) -> String {
    let mut out = String::new();
    for b in raw.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    out
}

pub fn folder_detail(
    paused: bool,
    folder: &crate::pair::FolderEntry,
    status: &FolderStatus,
    devices: &[crate::pair::DeviceConfig],
    connected: &HashMap<String, bool>,
    pause_reason: &str,
    now: i64,
    my_id: &str,
) -> String {
    if status.syncing() {
        if status.state == "scanning" {
            return "Checking for changes".into();
        }
        if status.need_files > 0 {
            if status.need_files == 1 {
                return "1 file left".into();
            }
            return format!("{} files left", status.need_files);
        }
    }
    if status.pull_errors > 0 {
        if status.pull_errors == 1 {
            return "Couldn't sync 1 file".into();
        }
        return format!("Couldn't sync {} files", status.pull_errors);
    }
    if paused && !pause_reason.is_empty() {
        return pause_reason.to_string();
    }
    if status.state == "idle" {
        let mut name_by_id: HashMap<String, &crate::pair::DeviceConfig> = HashMap::new();
        for device in devices {
            let canonical = crate::pair::canonical_of(&device.device_id);
            if !canonical.is_empty() {
                name_by_id.insert(canonical, device);
            }
        }
        let mut shared: Vec<String> = Vec::new();
        let self_canonical = crate::pair::canonical_of(my_id);
        for entry in &folder.devices {
            let canonical = crate::pair::canonical_of(entry);
            if canonical.is_empty() || canonical == self_canonical {
                continue;
            }
            if name_by_id.contains_key(&canonical) {
                shared.push(canonical);
            }
        }
        let any_connected = shared.iter().any(|id| connected.get(id).copied().unwrap_or(false));
        if !shared.is_empty() && !any_connected {
            if shared.len() == 1 {
                let device = name_by_id.get(&shared[0]).unwrap();
                let name = if device.name.is_empty() { shared[0].clone() } else { device.name.clone() };
                return format!("Waiting for {} to come online", name);
            }
            return format!("Waiting for {} devices to come online", shared.len());
        }
        if let Ok(changed) = parse_rfc3339_seconds(&status.state_changed) {
            if now - changed < 60 {
                return "Synced just now".into();
            }
            return format!("Synced {}", relative_past(now, changed));
        }
    }
    String::new()
}

pub fn parse_rfc3339_seconds(raw: &str) -> Result<i64, ()> {
    let trimmed = raw.trim_end_matches('Z');
    let (date, time) = trimmed.split_once('T').ok_or(())?;
    let mut date_parts = date.split('-');
    let year: i64 = date_parts.next().ok_or(())?.parse().map_err(|_| ())?;
    let month: i64 = date_parts.next().ok_or(())?.parse().map_err(|_| ())?;
    let day: i64 = date_parts.next().ok_or(())?.parse().map_err(|_| ())?;
    let time_main = time.split(['+', '-']).next().unwrap_or(time);
    let time_main = time_main.split('.').next().unwrap_or(time_main);
    let mut time_parts = time_main.split(':');
    let hour: i64 = time_parts.next().ok_or(())?.parse().map_err(|_| ())?;
    let minute: i64 = time_parts.next().ok_or(())?.parse().map_err(|_| ())?;
    let second: i64 = time_parts.next().ok_or(())?.parse().map_err(|_| ())?;
    let mut days: i64 = 0;
    let mut y = 1970;
    while y < year {
        days += if leap(y) { 366 } else { 365 };
        y += 1;
    }
    let month_days = [31, 28 + leap(year) as i64, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    for m in 0..(month - 1) {
        days += month_days[m as usize];
    }
    days += day - 1;
    Ok(days * 86400 + hour * 3600 + minute * 60 + second)
}

fn leap(year: i64) -> bool {
    (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
}

pub fn now_seconds() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}
