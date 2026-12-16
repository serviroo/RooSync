use crate::status::url_escape;
use crate::syncconfig::RestClient;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};
#[cfg(not(target_os = "macos"))]
use std::time::{Duration, Instant};

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Transfers {
    pub folder: String,
    pub sequence: i64,
    pub order: String,
    pub data_saver: bool,
    pub metered: bool,
    pub peers: Vec<Peer>,
    pub files: Vec<File>,
    pub more: bool,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Peer {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    pub state: String,
    pub need_items: i64,
    pub need_bytes: i64,
    pub need_deletes: i64,
    pub global_bytes: i64,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct File {
    pub name: String,
    pub size: i64,
    pub state: String,
    #[serde(rename = "deviceID")]
    pub device_id: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct TransferSnapshot {
    pub transfer: Transfers,
    pub fetched_at: i64,
    pub stale_reason: Option<String>,
}

impl TransferSnapshot {
    pub fn stale(&self, now: i64) -> bool {
        self.stale_reason.is_some() || now - self.fetched_at > 30
    }
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub struct DisplayCache {
    pub identity: String,
    pub profile: String,
    pub folders: Vec<CachedFolder>,
    pub transfers: HashMap<String, TransferSnapshot>,
    #[serde(default)]
    pub peer_names: HashMap<String, String>,
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub struct CachedFolder {
    pub id: String,
    pub label: String,
    pub path: String,
    pub resolved_path: String,
    pub paused: bool,
    #[serde(default)]
    pub folder_type: String,
}

pub fn fetch(client: &RestClient, id: &str) -> Result<Transfers, String> {
    let body = client.do_request("GET", &format!("/rest/roosync/v1/transfers?folder={}&perpage=500", url_escape(id)), None)?;
    let value: Transfers = serde_json::from_slice(&body).map_err(|e| e.to_string())?;
    if value.folder != id {
        return Err("Folder changed. Refresh and try again.".into());
    }
    Ok(value)
}

pub fn fresh_peer_label(peer: &Peer, name: &str, label: &str, snapshot_stale: bool, paused: bool, sequence_matches: bool, connected: bool) -> String {
    peer_label(peer, name, label, snapshot_stale || paused || !sequence_matches || !connected)
}

fn peer_needs_parts(peer: &Peer) -> Vec<String> {
    let mut parts = Vec::new();
    if peer.need_items > 0 {
        parts.push(format!("{} item{}", peer.need_items, if peer.need_items == 1 { "" } else { "s" }));
    }
    if peer.need_bytes > 0 {
        parts.push(crate::status::format_bytes(peer.need_bytes));
    }
    if peer.need_deletes > 0 {
        parts.push(format!("{} delete{}", peer.need_deletes, if peer.need_deletes == 1 { "" } else { "s" }));
    }
    parts
}

pub fn peer_label(peer: &Peer, name: &str, label: &str, stale: bool) -> String {
    if !stale && peer.state == "confirmed" {
        return format!("Synced with {}", name);
    }
    let parts = peer_needs_parts(peer);
    match peer.state.as_str() {
        "notSharing" => format!("Accept {} on {}", label, name),
        "offline" => {
            if parts.is_empty() {
                format!("Reconnecting to {}", name)
            } else {
                format!("Reconnecting to {}: {} left (last known)", name, parts.join(", "))
            }
        }
        "paused" => format!("Paused on {}", name),
        "confirmed" => {
            if parts.is_empty() {
                format!("Last known sync state with {}", name)
            } else {
                format!("Last known state with {}: {} left", name, parts.join(", "))
            }
        }
        _ => {
            if parts.is_empty() {
                format!("Waiting for {}", name)
            } else {
                format!("{} left for {}", parts.join(", "), name)
            }
        }
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct NetworkSample {
    pub metered: bool,
    pub usable: bool,
    pub signature: String,
}

#[cfg(not(target_os = "macos"))]
struct SampleCache {
    at: Instant,
    sample: NetworkSample,
}

#[cfg(all(target_os = "linux", feature = "ui"))]
fn linux_nm_dbus_sample(default_device: &str) -> Option<(bool, bool)> {
    static CONN: OnceLock<Mutex<Option<zbus::blocking::Connection>>> = OnceLock::new();
    let cell = CONN.get_or_init(|| Mutex::new(None));
    for attempt in 0..2 {
        let conn = {
            let mut guard = cell.lock().unwrap();
            if guard.is_none() {
                match zbus::blocking::Connection::system() {
                    Ok(c) => *guard = Some(c),
                    Err(_) => return None,
                }
            }
            guard.as_ref().cloned()?
        };
        let nm = match zbus::blocking::Proxy::new(
            &conn,
            "org.freedesktop.NetworkManager",
            "/org/freedesktop/NetworkManager",
            "org.freedesktop.NetworkManager",
        ) {
            Ok(p) => p,
            Err(_) => {
                *cell.lock().unwrap() = None;
                if attempt == 0 {
                    continue;
                }
                return None;
            }
        };
        let dev_path: zbus::zvariant::OwnedObjectPath = match nm.call("GetDeviceByIpIface", &(default_device,)) {
            Ok(path) => path,
            Err(zbus::Error::MethodError(..)) => return None,
            Err(_) => {
                *cell.lock().unwrap() = None;
                if attempt == 0 {
                    continue;
                }
                return None;
            }
        };
        let dev = match zbus::blocking::Proxy::new(
            &conn,
            "org.freedesktop.NetworkManager",
            dev_path.as_str(),
            "org.freedesktop.NetworkManager.Device",
        ) {
            Ok(p) => p,
            Err(_) => {
                *cell.lock().unwrap() = None;
                if attempt == 0 {
                    continue;
                }
                return None;
            }
        };
        let state: u32 = match dev.get_property("State") {
            Ok(v) => v,
            Err(_) => {
                *cell.lock().unwrap() = None;
                if attempt == 0 {
                    continue;
                }
                return None;
            }
        };
        if state < 30 {
            return Some((true, true));
        }
        if state != 100 {
            return Some((false, true));
        }
        let metered_code: u32 = match dev.get_property("Metered") {
            Ok(v) => v,
            Err(_) => {
                *cell.lock().unwrap() = None;
                if attempt == 0 {
                    continue;
                }
                return None;
            }
        };
        let unmetered = metered_code == 2 || metered_code == 4;
        return Some((true, !unmetered));
    }
    None
}

#[cfg(all(target_os = "linux", not(feature = "ui")))]
fn linux_nm_dbus_sample(_default_device: &str) -> Option<(bool, bool)> {
    None
}

#[cfg(target_os = "linux")]
fn linux_network_sample() -> NetworkSample {
    let mut default_device = String::new();
    let mut route_signature = String::new();
    if let Ok(routes) = std::fs::read_to_string("/proc/net/route") {
        for line in routes.lines().skip(1) {
            let mut fields = line.split_whitespace();
            let iface = fields.next().unwrap_or_default();
            if fields.next() == Some("00000000") {
                default_device = iface.to_string();
                route_signature = line.split_whitespace().collect::<Vec<_>>().join(":");
                break;
            }
        }
    }
    if let Ok(v6_routes) = std::fs::read_to_string("/proc/net/ipv6_route") {
        for line in v6_routes.lines() {
            let fields: Vec<&str> = line.split_whitespace().collect();
            if fields.len() < 10 {
                continue;
            }
            if fields[0] != "00000000000000000000000000000000" || fields[1] != "00" || fields[9] == "lo" {
                continue;
            }
            let flags = u32::from_str_radix(fields[8], 16).unwrap_or(0);
            if (flags & 0x0001) == 0 || (flags & 0x0200) != 0 {
                continue;
            }
            if default_device.is_empty() {
                default_device = fields[9].to_string();
            }
            if !route_signature.is_empty() {
                route_signature.push('|');
            }
            route_signature.push_str(fields[4]);
            route_signature.push(':');
            route_signature.push_str(fields[9]);
            break;
        }
    }
    let mut usable = !default_device.is_empty();
    let mut metered = true;
    if !default_device.is_empty() {
        if let Some((dbus_usable, dbus_metered)) = linux_nm_dbus_sample(&default_device) {
            usable = dbus_usable;
            metered = dbus_metered;
        } else {
            let mut command = std::process::Command::new("nmcli");
            command
                .env("LC_ALL", "C")
                .args(["-t", "-f", "GENERAL.DEVICE,GENERAL.STATE,GENERAL.METERED", "device", "show"]);
            if let Ok(output) = command.output() {
                if output.status.success() {
                    let text = String::from_utf8_lossy(&output.stdout);
                    for section in text.split("\n\n") {
                        let mut device = "";
                        let mut state = "";
                        let mut metered_value = "";
                        for line in section.lines() {
                            if let Some((key, value)) = line.split_once(':') {
                                match key {
                                    "GENERAL.DEVICE" => device = value,
                                    "GENERAL.STATE" => state = value,
                                    "GENERAL.METERED" => metered_value = value,
                                    _ => {}
                                }
                            }
                        }
                        let state_code = state.split_whitespace().next().and_then(|s| s.parse::<u32>().ok());
                        let connected = state_code == Some(100) || state.eq_ignore_ascii_case("connected");
                        if device == default_device {
                            if connected {
                                usable = true;
                                metered = !metered_value.starts_with("no");
                            } else if matches!(state_code, Some(c) if c >= 30) {
                                usable = false;
                                metered = true;
                            }
                            break;
                        }
                    }
                }
            }
        }
    }
    NetworkSample {
        metered,
        usable,
        signature: format!("{}:{}", route_signature, metered),
    }
}

#[cfg(target_os = "macos")]
mod mac_network {
    use super::NetworkSample;
    use std::ffi::c_void;
    use std::sync::{Condvar, Mutex, OnceLock};
    use std::time::Duration;

    #[link(name = "Network", kind = "framework")]
    unsafe extern "C" {
        fn nw_path_monitor_create() -> *mut c_void;
        fn nw_path_monitor_set_queue(m: *mut c_void, q: *mut c_void);
        fn nw_path_monitor_set_update_handler(m: *mut c_void, b: *mut c_void);
        fn nw_path_monitor_start(m: *mut c_void);
        fn nw_path_get_status(p: *mut c_void) -> i32;
        fn nw_path_is_expensive(p: *mut c_void) -> bool;
        fn nw_path_is_constrained(p: *mut c_void) -> bool;
        fn dispatch_queue_create(label: *const std::ffi::c_char, attr: *const c_void) -> *mut c_void;
    }

    static GENERATION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

    fn sample_cell() -> &'static (Mutex<Option<NetworkSample>>, Condvar) {
        static SAMPLE: OnceLock<(Mutex<Option<NetworkSample>>, Condvar)> = OnceLock::new();
        SAMPLE.get_or_init(|| (Mutex::new(None), Condvar::new()))
    }

    fn install_monitor() {
        static STARTED: OnceLock<()> = OnceLock::new();
        STARTED.get_or_init(|| {
            unsafe {
                let monitor = nw_path_monitor_create();
                let queue = dispatch_queue_create(c"com.rooindustries.roosync.net".as_ptr(), std::ptr::null());
                nw_path_monitor_set_queue(monitor, queue);
                let handler = block2::RcBlock::new(|path: *mut c_void| {
                    let status = nw_path_get_status(path);
                    let generation = GENERATION.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
                    let sample = NetworkSample {
                        usable: status == 1,
                        metered: nw_path_is_expensive(path) || nw_path_is_constrained(path),
                        signature: generation.to_string(),
                    };
                    let (lock, cvar) = sample_cell();
                    *lock.lock().unwrap() = Some(sample);
                    cvar.notify_all();
                });
                nw_path_monitor_set_update_handler(monitor, block2::RcBlock::as_ptr(&handler).cast());
                nw_path_monitor_start(monitor);
                std::mem::forget(handler);
            }
            let (lock, cvar) = sample_cell();
            let guard = lock.lock().unwrap();
            let _ = cvar.wait_timeout_while(guard, Duration::from_millis(250), |s| s.is_none());
        });
    }

    pub fn sample() -> NetworkSample {
        install_monitor();
        sample_cell()
            .0
            .lock()
            .unwrap()
            .clone()
            .unwrap_or(NetworkSample { metered: true, usable: false, signature: "initial".into() })
    }
}

#[cfg(target_os = "macos")]
fn os_network_sample() -> NetworkSample {
    mac_network::sample()
}

#[cfg(target_os = "windows")]
fn windows_best_interface() -> Option<u32> {
    #[link(name = "iphlpapi")]
    extern "system" {
        fn GetBestInterface(dest_addr: u32, best_if_index: *mut u32) -> u32;
    }
    let mut idx = 0u32;
    let rc = unsafe { GetBestInterface(0x01010101u32.to_be(), &mut idx) };
    if rc == 0 {
        Some(idx)
    } else {
        None
    }
}

#[cfg(target_os = "windows")]
#[repr(C)]
struct NlNetworkConnectivityHint {
    connectivity_level: i32,
    connectivity_cost: i32,
    approaching_data_limit: u8,
    over_data_limit: u8,
    roaming: u8,
}

#[cfg(target_os = "windows")]
fn windows_connectivity_hint() -> Option<NlNetworkConnectivityHint> {
    use std::ffi::c_void;
    type HintFn = unsafe extern "system" fn(*mut NlNetworkConnectivityHint) -> u32;
    #[link(name = "kernel32")]
    extern "system" {
        fn GetModuleHandleA(module_name: *const u8) -> *mut c_void;
        fn LoadLibraryA(module_name: *const u8) -> *mut c_void;
        fn GetProcAddress(module: *mut c_void, proc_name: *const u8) -> *mut c_void;
    }
    static FN: OnceLock<Option<HintFn>> = OnceLock::new();
    let func = *FN.get_or_init(|| unsafe {
        let mut module = GetModuleHandleA(b"iphlpapi.dll\0".as_ptr());
        if module.is_null() {
            module = LoadLibraryA(b"iphlpapi.dll\0".as_ptr());
        }
        if module.is_null() {
            return None;
        }
        let sym = GetProcAddress(module, b"GetNetworkConnectivityHint\0".as_ptr());
        if sym.is_null() {
            return None;
        }
        Some(std::mem::transmute::<*mut c_void, HintFn>(sym))
    });
    let func = func?;
    let mut hint = NlNetworkConnectivityHint {
        connectivity_level: 0,
        connectivity_cost: 0,
        approaching_data_limit: 0,
        over_data_limit: 0,
        roaming: 0,
    };
    if unsafe { func(&mut hint) } == 0 && hint.connectivity_level != 0 {
        Some(hint)
    } else {
        None
    }
}

#[cfg(target_os = "windows")]
fn windows_best_route() -> Option<(u32, u32)> {
    #[link(name = "iphlpapi")]
    extern "system" {
        fn GetBestRoute(dest_addr: u32, source_addr: u32, best_route: *mut u32) -> u32;
    }
    let mut row = [0u32; 14];
    let rc = unsafe { GetBestRoute(0x01010101u32.to_be(), 0, row.as_mut_ptr()) };
    if rc == 0 {
        Some((row[4], row[3]))
    } else {
        None
    }
}

#[cfg(target_os = "windows")]
fn windows_route_generation() -> u64 {
    use std::ffi::c_void;
    use std::sync::atomic::{AtomicU64, Ordering};
    static ROUTE_GEN: AtomicU64 = AtomicU64::new(0);
    static INSTALLED: OnceLock<()> = OnceLock::new();
    unsafe extern "system" fn on_route_change(_ctx: *mut c_void, _row: *mut c_void, _kind: i32) {
        ROUTE_GEN.fetch_add(1, Ordering::Relaxed);
    }
    INSTALLED.get_or_init(|| unsafe {
        type NotifyFn = unsafe extern "system" fn(
            u16,
            unsafe extern "system" fn(*mut c_void, *mut c_void, i32),
            *mut c_void,
            u8,
            *mut *mut c_void,
        ) -> u32;
        #[link(name = "kernel32")]
        extern "system" {
            fn GetModuleHandleA(module_name: *const u8) -> *mut c_void;
            fn LoadLibraryA(module_name: *const u8) -> *mut c_void;
            fn GetProcAddress(module: *mut c_void, proc_name: *const u8) -> *mut c_void;
        }
        let mut module = GetModuleHandleA(b"iphlpapi.dll\0".as_ptr());
        if module.is_null() {
            module = LoadLibraryA(b"iphlpapi.dll\0".as_ptr());
        }
        if !module.is_null() {
            let sym = GetProcAddress(module, b"NotifyRouteChange2\0".as_ptr());
            if !sym.is_null() {
                let notify: NotifyFn = std::mem::transmute::<*mut c_void, NotifyFn>(sym);
                let mut handle: *mut c_void = std::ptr::null_mut();
                let _ = notify(0, on_route_change, std::ptr::null_mut(), 0, &mut handle);
            }
        }
    });
    ROUTE_GEN.load(Ordering::Relaxed)
}

#[cfg(target_os = "windows")]
fn os_network_sample() -> NetworkSample {
    let iface = windows_best_interface();
    let route = windows_best_route();
    let route_gen = windows_route_generation();
    if let Some(hint) = windows_connectivity_hint() {
        let usable = matches!(hint.connectivity_level, 2 | 3 | 4);
        let metered = hint.connectivity_cost != 1 || hint.over_data_limit != 0 || hint.roaming != 0;
        return NetworkSample {
            metered,
            usable,
            signature: format!(
                "{:?}:{:?}:{}:{}:{}:{}:{}:{}",
                iface,
                route,
                route_gen,
                hint.connectivity_level,
                hint.connectivity_cost,
                hint.approaching_data_limit,
                hint.over_data_limit,
                hint.roaming
            ),
        };
    }
    let script = "$p=[Windows.Networking.Connectivity.NetworkInformation,Windows.Networking.Connectivity,ContentType=WindowsRuntime]::GetInternetConnectionProfile(); if($null -eq $p){'unusable'} else {'usable'; $p.ProfileName; if($null -ne $p.NetworkAdapter){$p.NetworkAdapter.NetworkAdapterId.ToString()}; $c=$p.GetConnectionCost(); $c.NetworkCostType.ToString() }";
    let mut command = std::process::Command::new("powershell");
    command.args(["-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", script]);
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x08000000;
        command.creation_flags(CREATE_NO_WINDOW);
    }
    let text = command
        .output()
        .ok()
        .filter(|output| output.status.success())
        .map(|output| String::from_utf8_lossy(&output.stdout).to_string())
        .unwrap_or_default();
    let usable = text.lines().any(|line| line.trim() == "usable");
    let cost = text.lines().last().unwrap_or("").trim().to_ascii_lowercase();
    NetworkSample {
        metered: cost != "unrestricted",
        usable,
        signature: text.lines().collect::<Vec<_>>().join("|"),
    }
}

#[cfg(target_os = "linux")]
fn os_network_sample() -> NetworkSample {
    linux_network_sample()
}

#[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
fn os_network_sample() -> NetworkSample {
    NetworkSample { metered: true, usable: true, signature: "unknown".into() }
}

#[cfg(target_os = "macos")]
pub fn network_sample() -> NetworkSample {
    os_network_sample()
}

#[cfg(not(target_os = "macos"))]
pub fn network_sample() -> NetworkSample {
    static CACHE: OnceLock<Mutex<Option<SampleCache>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(None));
    if let Some(cached) = &cache.lock().unwrap().as_ref() {
        if cached.at.elapsed() < Duration::from_secs(10) {
            return cached.sample.clone();
        }
    }
    let sample = os_network_sample();
    *cache.lock().unwrap() = Some(SampleCache { at: Instant::now(), sample: sample.clone() });
    sample
}

pub fn effective_network_sample() -> NetworkSample {
    let mut sample = network_sample();
    if let Ok(settings) = crate::settings::load_settings() {
        if let Some(override_metered) = settings.connection_metered {
            sample.metered = override_metered;
        }
    }
    sample
}

pub fn report_network(client: &RestClient, metered: bool, usable: bool, changed: bool) -> Result<(), String> {
    let body = serde_json::json!({ "metered": metered, "usable": usable, "changed": changed });
    client.do_request("POST", "/rest/roosync/v1/network", Some(body.to_string().as_bytes()))?;
    Ok(())
}

pub fn report_current_network(client: &RestClient, startup: bool) {
    report_current_network_with_start(client, startup, None);
}

pub fn report_current_network_with_start(client: &RestClient, startup: bool, known_start: Option<&str>) {
    static LAST: OnceLock<Mutex<Option<(bool, bool, String, String)>>> = OnceLock::new();
    let sample = effective_network_sample();
    let engine_start = match known_start {
        Some(value) if !value.is_empty() => value.to_string(),
        _ => client
            .do_request("GET", "/rest/system/status", None)
            .ok()
            .and_then(|data| serde_json::from_slice::<serde_json::Value>(&data).ok())
            .and_then(|value| value.get("startTime").and_then(|item| item.as_str()).map(str::to_string))
            .unwrap_or_default(),
    };
    let key = (sample.metered, sample.usable, sample.signature.clone(), engine_start);
    let last = LAST.get_or_init(|| Mutex::new(None));
    let mut guard = last.lock().unwrap();
    let changed = startup || guard.as_ref() != Some(&key);
    if !changed {
        return;
    }
    if report_network(client, sample.metered, sample.usable, changed).is_ok() {
        *guard = Some(key);
    }
}

fn cache_path(profile: &str) -> Result<String, String> {
    let dir = crate::engine::state_dir()?;
    use sha2::Digest;
    let digest = sha2::Sha256::digest(profile.as_bytes());
    let key = digest.iter().take(8).map(|b| format!("{:02x}", b)).collect::<String>();
    Ok(format!("{}/transfer-display-{}.json", dir, key))
}

pub fn load_display_cache(profile: &str, identity: &str) -> Option<DisplayCache> {
    let path = cache_path(profile).ok()?;
    let data = std::fs::read_to_string(path).ok()?;
    let cache: DisplayCache = serde_json::from_str(&data).ok()?;
    if cache.profile != profile || cache.identity != identity {
        return None;
    }
    Some(cache)
}

pub fn save_display_cache(profile: &str, cache: &DisplayCache) -> bool {
    let Ok(path) = cache_path(profile) else { return false };
    let Ok(data) = serde_json::to_string(cache) else { return false };
    let temporary = format!("{}.{}.tmp", path, std::process::id());
    if std::fs::write(&temporary, data).is_ok() {
        if std::fs::rename(&temporary, path).is_ok() {
            return true;
        }
        let _ = std::fs::remove_file(temporary);
    } else {
        let _ = std::fs::remove_file(temporary);
    }
    false
}

pub fn digest_file(path: &std::path::Path) -> Result<String, String> {
    use sha2::Digest;
    let mut file = std::fs::File::open(path).map_err(|e| format!("could not open {}: {}", path.display(), e))?;
    let mut hasher = sha2::Sha256::new();
    std::io::copy(&mut file, &mut hasher).map_err(|e| format!("could not read {}: {}", path.display(), e))?;
    Ok(hasher.finalize().iter().map(|b| format!("{:02x}", b)).collect())
}
