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

#[derive(Clone, Debug, Default, serde::Deserialize)]
#[serde(default, rename_all = "camelCase")]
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

    pub fn scanning(&self) -> bool {
        matches!(self.state.as_str(), "scanning" | "scan-waiting")
    }

    pub fn cleaning(&self) -> bool {
        matches!(self.state.as_str(), "cleaning" | "clean-waiting")
    }

    pub fn transferring(&self) -> bool {
        matches!(self.state.as_str(), "syncing" | "sync-preparing" | "sync-waiting")
    }

    pub fn syncing(&self) -> bool {
        self.transferring() || self.scanning() || self.cleaning()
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
        if self.scanning() {
            return "Scanning".into();
        }
        if self.cleaning() {
            return "Cleaning".into();
        }
        if self.transferring() || self.need_bytes > 0 {
            return "Syncing".into();
        }
        if self.state == "idle" {
            return "Idle".into();
        }
        if self.state.is_empty() {
            return "Unknown".into();
        }
        let mut chars = self.state.chars();
        let first = chars.next().unwrap().to_uppercase().collect::<String>();
        format!("{}{}", first, chars.as_str())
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

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct ConflictFile {
    pub path: String,
    pub name: String,
    pub original_path: String,
    pub modifier_id: String,
    pub original_exists: bool,
    pub conflict_digest: Option<String>,
    pub original_digest: Option<String>,
    pub conflict_size: i64,
    pub original_size: i64,
    pub conflict_preview: Option<String>,
    pub original_preview: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConflictChoice {
    Original,
    Copy,
    Both,
}

struct ConflictParts {
    original_name: String,
    modifier: String,
}

fn conflict_parts(name: &str) -> Option<(ConflictParts, usize, usize)> {
    let (start, end) = conflict_token_len(name)?;
    let stem = &name[..start];
    let ext = &name[end..];
    if (stem.is_empty() && ext != ".syncthing") || stem == "." || stem == ".." || name.contains(['/', '\\']) || name.chars().any(char::is_control) {
        return None;
    }
    let original_name = format!("{}{}", stem, ext);
    if matches!(original_name.to_ascii_lowercase().as_str(), ".stfolder" | ".stversions" | ".stignore")
        || original_name.starts_with(".syncthing.") || original_name.starts_with("~syncthing~") {
        return None;
    }
    let token = &name[start + ".sync-conflict-".len()..end];
    let modifier = token.get(16..).unwrap_or("");
    let modifier = match modifier.split_once('-') {
        Some((id, hash)) if id.len() == 7 && hash.len() == 16 && hash.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) => id,
        _ => modifier,
    };
    Some((ConflictParts { original_name, modifier: modifier.into() }, start, end))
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

fn conflict_file_for_path(path: &std::path::Path) -> Option<ConflictFile> {
    let name = path.file_name()?.to_str()?.to_string();
    let (parts, _, _) = conflict_parts(&name)?;
    let original_path = path.parent()?.join(&parts.original_name).to_str()?.to_string();
    let metadata = std::fs::symlink_metadata(path).ok()?;
    let original_metadata = std::fs::symlink_metadata(&original_path).ok();
    Some(ConflictFile {
        path: path.to_str()?.to_string(),
        name,
        original_path,
        modifier_id: parts.modifier,
        original_exists: original_metadata.as_ref().map(|m| m.file_type().is_file() && !m.file_type().is_symlink()).unwrap_or(false),
        conflict_digest: None,
        original_digest: None,
        conflict_size: metadata.len() as i64,
        original_size: original_metadata.map(|m| m.len() as i64).unwrap_or(0),
        conflict_preview: None,
        original_preview: None,
    })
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
            let raw_name = entry.file_name();
            let name_bytes = raw_name.as_encoded_bytes();
            if dir == std::path::Path::new(folder_path) && [".stversions", ".stfolder", ".stignore"].iter().any(|n| name_bytes.eq_ignore_ascii_case(n.as_bytes())) {
                continue;
            }
            let file_type = match entry.file_type() {
                Ok(t) => t,
                Err(_) => continue,
            };
            if file_type.is_symlink() {
                continue;
            }
            if file_type.is_dir() {
                stack.push(entry.path());
                continue;
            }
            if !file_type.is_file() {
                continue;
            }
            if !name_bytes.windows(15).any(|w| w == b".sync-conflict-") {
                continue;
            }
            if let Some(file) = conflict_file_for_path(&entry.path()) {
                out.push(file);
            }
        }
    }
    out.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    out
}

pub fn review_conflict(folder_path: &str, conflict_path: &str) -> Result<ConflictFile, String> {
    validate_conflict_paths(folder_path, std::path::Path::new(conflict_path))?;
    let path = std::path::Path::new(conflict_path);
    let mut file = conflict_file_for_path(path).ok_or("the file is not a valid sync conflict copy")?;
    file.conflict_digest = Some(crate::transfers::digest_file(path)?);
    file.conflict_preview = conflict_preview(&file.path).map(|preview| preview.chars().take(240).collect());
    let original = std::path::Path::new(&file.original_path);
    if file.original_exists {
        file.original_digest = Some(crate::transfers::digest_file(original)?);
        file.original_preview = conflict_preview(&file.original_path).map(|preview| preview.chars().take(240).collect());
    }
    Ok(file)
}

fn validate_conflict_paths(folder_path: &str, path: &std::path::Path) -> Result<std::path::PathBuf, String> {
    if path.file_name().and_then(|n| n.to_str()).and_then(conflict_parts).is_none() {
        return Err("the file is not a sync conflict copy".into());
    }
    let root_meta = std::fs::symlink_metadata(folder_path).map_err(|e| format!("could not inspect the folder: {}", e))?;
    if root_meta.file_type().is_symlink() || !root_meta.file_type().is_dir() {
        return Err("the folder is not a real directory".into());
    }
    let meta = std::fs::symlink_metadata(path).map_err(|e| format!("could not inspect the conflict copy: {}", e))?;
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return Err("the conflict copy is not a regular file".into());
    }
    let folder_canon = std::fs::canonicalize(folder_path).map_err(|e| format!("could not resolve the folder path: {}", e))?;
    let file_canon = std::fs::canonicalize(path).map_err(|e| format!("could not resolve the conflict copy path: {}", e))?;
    if !file_canon.starts_with(&folder_canon) || file_canon == folder_canon {
        return Err("the conflict copy is outside its folder".into());
    }
    let relative = file_canon.strip_prefix(&folder_canon).map_err(|_| "the conflict copy is outside its folder")?;
    let mut ancestor = folder_canon.clone();
    let components: Vec<_> = relative.components().collect();
    for component in components.iter().take(components.len().saturating_sub(1)) {
        ancestor.push(component.as_os_str());
        let meta = std::fs::symlink_metadata(&ancestor).map_err(|e| format!("could not inspect the conflict path: {}", e))?;
        if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
            return Err("the conflict path crosses a link or non-directory".into());
        }
    }
    Ok(file_canon)
}

fn validate_original_path(folder_canon: &std::path::Path, original: &std::path::Path) -> Result<(), String> {
    let parent = original.parent().ok_or("the original file has no parent directory")?;
    let parent_canon = std::fs::canonicalize(parent).map_err(|e| format!("could not resolve the original file path: {}", e))?;
    if !parent_canon.starts_with(folder_canon) {
        return Err("the original file is outside its folder".into());
    }
    let relative = parent_canon.strip_prefix(folder_canon).map_err(|_| "the original file is outside its folder")?;
    let mut ancestor = folder_canon.to_path_buf();
    for component in relative.components() {
        ancestor.push(component.as_os_str());
        let meta = std::fs::symlink_metadata(&ancestor).map_err(|e| format!("could not inspect the original file path: {}", e))?;
        if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
            return Err("the original file path crosses a link or non-directory".into());
        }
    }
    if let Ok(meta) = std::fs::symlink_metadata(original) {
        if meta.file_type().is_symlink() || !meta.file_type().is_file() {
            return Err("the original file is not a regular file".into());
        }
    }
    Ok(())
}


fn move_file_without_overwrite(source: &std::path::Path, target: &std::path::Path) -> std::io::Result<()> {
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    {
        use std::ffi::CString;
        let from = CString::new(source.as_os_str().as_encoded_bytes())?;
        let to = CString::new(target.as_os_str().as_encoded_bytes())?;
        #[cfg(target_os = "linux")]
        let result = unsafe { libc::renameat2(libc::AT_FDCWD, from.as_ptr(), libc::AT_FDCWD, to.as_ptr(), libc::RENAME_NOREPLACE) };
        #[cfg(target_os = "macos")]
        let result = unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL) };
        if result != 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(())
    }
    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;
        #[link(name = "kernel32")]
        extern "system" {
            fn MoveFileW(from: *const u16, to: *const u16) -> i32;
        }
        let wide = |p: &std::path::Path| p.as_os_str().encode_wide().chain([0]).collect::<Vec<_>>();
        if unsafe { MoveFileW(wide(source).as_ptr(), wide(target).as_ptr()) } == 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(())
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
    Err(std::io::ErrorKind::Unsupported.into())
}

fn replace_file_atomic(source: &std::path::Path, target: &std::path::Path) -> Result<(), String> {
    std::fs::rename(source, target).map_err(|e| format!("could not replace the original atomically: {}", e))
}

pub fn resolve_conflict(folder_path: &str, expected: &ConflictFile, choice: ConflictChoice, check_candidate: impl Fn(&str) -> Result<u64, String>) -> Result<(), String> {
    let conflict_path = std::path::Path::new(&expected.path);
    let folder_canon = std::fs::canonicalize(folder_path).map_err(|e| format!("could not resolve the folder path: {}", e))?;
    let original = std::path::Path::new(&expected.original_path);
    let validate = || {
        let current = review_conflict(folder_path, &expected.path)?;
        if current.original_path != expected.original_path || current.conflict_digest != expected.conflict_digest
            || current.original_exists != expected.original_exists || current.original_digest != expected.original_digest {
            return Err("the conflict changed while it was open; review it again".into());
        }
        validate_original_path(&folder_canon, original)
    };
    let prepare = |candidate: &std::path::Path| -> Result<(), String> {
        let relative = candidate.strip_prefix(folder_path).ok().and_then(|p| p.to_str()).ok_or("invalid conflict path")?;
        let stamp = check_candidate(relative)?;
        validate()?;
        if stamp != 0 {
            use std::time::{Duration, UNIX_EPOCH};
            let time = UNIX_EPOCH.checked_add(Duration::from_secs(stamp)).ok_or("invalid restore time")?;
            let mut options = std::fs::File::options();
            #[cfg(windows)]
            {
                use std::os::windows::fs::OpenOptionsExt;
                const FILE_READ_ATTRIBUTES: u32 = 0x80;
                const FILE_WRITE_ATTRIBUTES: u32 = 0x100;
                options.access_mode(FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES);
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                options.custom_flags(libc::O_NOFOLLOW);
            }
            let file = options.read(true).open(conflict_path).map_err(|e| e.to_string())?;
            file.set_modified(time).map_err(|e| format!("could not mark the restored file for scanning: {}", e))?;
            if file.metadata().and_then(|m| m.modified()).map_err(|e| e.to_string())? != time {
                return Err("could not verify the restored file's modification time".into());
            }
        }
        Ok(())
    };
    validate()?;
    match choice {
        ConflictChoice::Both => {
            use unicode_normalization::UnicodeNormalization;
            let parent = conflict_path.parent().ok_or("the conflict copy has no parent directory")?;
            let name = conflict_path.file_name().and_then(|n| n.to_str()).ok_or("invalid conflict name")?;
            let (_, start, end) = conflict_parts(name).ok_or("invalid conflict name")?;
            let (stem, ext) = if start == 0 { (".syncthing", "") } else { (&name[..start], &name[end..]) };
            let key = |leaf: &str| leaf.nfc().collect::<String>().to_lowercase();
            let reserved_names = || -> Result<_, String> {
                let mut names = std::collections::HashSet::new();
                for entry in std::fs::read_dir(parent).map_err(|e| e.to_string())? {
                    let name = entry.map_err(|e| e.to_string())?.file_name();
                    if let Some((parts, _, _)) = name.to_str().and_then(conflict_parts) {
                        names.insert(key(&parts.original_name));
                    }
                }
                Ok(names)
            };
            let mut reserved = reserved_names()?;
            for counter in 1..100 {
                let number = if counter == 1 { String::new() } else { format!(" {}", counter) };
                let leaf = format!("{} (conflict copy{}){}", stem, number, ext).replace(".sync-conflict-", ".sync-copy-");
                let candidate = parent.join(&leaf);
                if reserved.contains(&key(&leaf)) || candidate.symlink_metadata().is_ok() {
                    continue;
                }
                prepare(&candidate)?;
                reserved = reserved_names()?;
                if reserved.contains(&key(&leaf)) {
                    continue;
                }
                match move_file_without_overwrite(conflict_path, &candidate) {
                    Ok(()) => return Ok(()),
                    Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                    Err(e) => return Err(format!("could not keep both versions: {}", e)),
                }
            }
            Err("too many existing conflict copies to pick a new name".into())
        }
        ConflictChoice::Copy => {
            prepare(original)?;
            if expected.original_exists {
                replace_file_atomic(conflict_path, original)
            } else {
                move_file_without_overwrite(conflict_path, original).map_err(|e| format!("could not restore the conflict copy: {}", e))
            }
        }
        ConflictChoice::Original => {
            if !expected.original_exists {
                return Err("the original file is missing".into());
            }
            std::fs::remove_file(conflict_path).map_err(|e| format!("could not remove the conflict copy: {}", e))
        }
    }
}

pub fn conflict_preview(path: &str) -> Option<String> {
    let path = std::path::Path::new(path);
    let meta = std::fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return None;
    }
    use std::io::Read;
    let mut file = std::fs::File::open(path).ok()?;
    let mut data = vec![0u8; 16 * 1024];
    let count = file.read(&mut data).ok()?;
    data.truncate(count);
    if data.contains(&0) {
        return None;
    }
    let text = String::from_utf8(data).ok()?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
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
    _now: i64,
    my_id: &str,
) -> String {
    if status.syncing() {
        if status.scanning() {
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

#[cfg(test)]
mod tests {
    use super::{folder_detail, FolderStatus};
    use std::collections::HashMap;

    #[test]
    fn summary_distinguishes_scanning_and_cleaning_from_syncing() {
        let mut status = FolderStatus { state: "scanning".into(), ..Default::default() };
        assert_eq!(status.summary(), "Scanning");
        assert!(status.scanning());
        assert!(!status.transferring());
        status.state = "cleaning".into();
        assert_eq!(status.summary(), "Cleaning");
        status.state = "syncing".into();
        assert_eq!(status.summary(), "Syncing");
        assert!(status.transferring());
        status.state = "idle".into();
        assert_eq!(status.summary(), "Idle");
    }

    #[test]
    fn idle_and_error_explanations_survive_pending_bytes() {
        let peer_id = "MFZWI3D-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYC-YLTMRWY";
        let my_id = "JBSWY3D-PEHPK3P-XPJBSWY-3DPEHPK-3PXPJBS-WY3DPEH-PK3PXPJ-BSWY3DU";
        let folder = crate::pair::FolderEntry {
            id: "f1".into(),
            label: "Docs".into(),
            path: "/tmp/docs".into(),
            resolved_path: "/tmp/docs".into(),
            folder_type: "sendreceive".into(),
            devices: vec![my_id.into(), peer_id.into()],
        };
        let devices = vec![crate::pair::DeviceConfig {
            device_id: peer_id.into(),
            name: "Mac".into(),
            addresses: vec![],
            allowed_networks: vec![],
            untrusted: false,
        }];
        let connected = HashMap::from([(peer_id.to_string(), false)]);

        let offline = FolderStatus { state: "idle".into(), need_files: 1, need_bytes: 1024, ..Default::default() };
        assert!(!offline.syncing());
        assert_eq!(
            folder_detail(false, &folder, &offline, &devices, &connected, "", 0, my_id),
            "Waiting for Mac to come online"
        );

        let errored = FolderStatus { state: "idle".into(), need_files: 1, need_bytes: 1024, pull_errors: 1, ..Default::default() };
        assert_eq!(
            folder_detail(false, &folder, &errored, &devices, &connected, "", 0, my_id),
            "Couldn't sync 1 file"
        );

        assert_eq!(
            folder_detail(true, &folder, &offline, &devices, &connected, "Waiting for Wi-Fi", 0, my_id),
            "Waiting for Wi-Fi"
        );
    }
}
