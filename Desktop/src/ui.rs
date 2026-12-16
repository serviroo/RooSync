use eframe::egui;
use std::collections::HashMap;
use std::sync::mpsc;

#[cfg(all(target_os = "linux", feature = "ui"))]
fn watch_portal_theme(ctx: egui::Context) {
    std::thread::spawn(move || {
        let scheme_theme = |scheme: u32| match scheme {
            1 => Some(egui::Theme::Dark),
            2 => Some(egui::Theme::Light),
            _ => None,
        };
        let connection = match zbus::blocking::Connection::session() {
            Ok(c) => c,
            Err(_) => return,
        };
        let proxy = match zbus::blocking::Proxy::new(
            &connection,
            "org.freedesktop.portal.Desktop",
            "/org/freedesktop/portal/desktop",
            "org.freedesktop.portal.Settings",
        ) {
            Ok(p) => p,
            Err(_) => return,
        };
        let read_scheme = || -> Option<egui::Theme> {
            let reply: zbus::zvariant::OwnedValue = proxy
                .call(
                    "Read",
                    &("org.freedesktop.appearance", "color-scheme"),
                )
                .ok()?;
            let scheme: u32 = reply.try_into().ok()?;
            scheme_theme(scheme)
        };
        if let Some(theme) = read_scheme() {
            ctx.set_theme(theme);
            ctx.request_repaint();
        }
        let mut signals = match proxy.receive_signal("SettingChanged") {
            Ok(s) => s,
            Err(_) => return,
        };
        while let Some(signal) = signals.next() {
            let body = signal.body();
            let parsed = body.deserialize::<(String, String, zbus::zvariant::OwnedValue)>();
            if let Ok((namespace, key, value)) = parsed {
                if namespace == "org.freedesktop.appearance" && key == "color-scheme" {
                    if let Ok(scheme) = u32::try_from(value) {
                        if let Some(theme) = scheme_theme(scheme) {
                            ctx.set_theme(theme);
                            ctx.request_repaint();
                        }
                    }
                }
            }
        }
    });
}

#[cfg(not(all(target_os = "linux", feature = "ui")))]
fn watch_portal_theme(_ctx: egui::Context) {}

pub fn run_main_window(invite: Option<String>) -> Result<(), String> {
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("RooSync")
            .with_inner_size([760.0, 600.0])
            .with_min_inner_size([640.0, 480.0])
            .with_icon(std::sync::Arc::new(
                eframe::icon_data::from_png_bytes(include_bytes!("../assets/icon-256.png"))
                    .expect("assets/icon-256.png"),
            )),
        ..Default::default()
    };
    eframe::run_native(
        "RooSync",
        options,
        Box::new(move |cc| {
            let mut fonts = egui::FontDefinitions::default();
            if let Some(proportional) = fonts.families.get(&egui::FontFamily::Proportional).cloned() {
                fonts.families.insert(egui::FontFamily::Name("semibold".into()), proportional);
            }
            cc.egui_ctx.set_fonts(fonts);
            watch_portal_theme(cc.egui_ctx.clone());
            load_system_fonts(cc.egui_ctx.clone());
            Ok(Box::new(RoosyncApp::new(invite.clone(), cc.egui_ctx.clone())))
        }),
    )
    .map_err(|e| format!("could not open the RooSync window: {}", e))
}

fn font_candidates() -> Vec<(&'static str, Vec<String>)> {
    let mut regular: Vec<String> = Vec::new();
    let mut semibold: Vec<String> = Vec::new();
    #[cfg(target_os = "windows")]
    {
        regular.push("C:\\Windows\\Fonts\\segoeui.ttf".into());
        semibold.push("C:\\Windows\\Fonts\\segoeuisb.ttf".into());
        semibold.push("C:\\Windows\\Fonts\\segoeuib.ttf".into());
    }
    #[cfg(target_os = "macos")]
    {
        regular.push("/System/Library/Fonts/SFNS.ttf".into());
        regular.push("/System/Library/Fonts/Supplemental/Arial.ttf".into());
        semibold.push("/System/Library/Fonts/SFNS.ttf".into());
    }
    #[cfg(target_os = "linux")]
    {
        let fc_match = |query: &str| -> Option<String> {
            let output = std::process::Command::new("fc-match")
                .args(["-f", "%{file}", query])
                .output()
                .ok()?;
            if !output.status.success() {
                return None;
            }
            let path = String::from_utf8_lossy(&output.stdout).trim().to_string();
            if path.is_empty() || !std::path::Path::new(&path).exists() {
                return None;
            }
            Some(path)
        };
        let mut fc_hit = false;
        if let Some(path) = fc_match("sans-serif") {
            regular.push(path);
            fc_hit = true;
        }
        if let Some(path) = fc_match("sans-serif:weight=demibold") {
            semibold.push(path);
        }
        if fc_hit {
            return vec![("ui-regular", regular), ("ui-semibold", semibold)];
        }
        let roots = ["/usr/share/fonts", "/usr/local/share/fonts"];
        let mut found: Vec<(String, String)> = Vec::new();
        fn scan(dir: &std::path::Path, depth: u32, out: &mut Vec<(String, String)>) {
            if depth > 4 {
                return;
            }
            let Ok(entries) = std::fs::read_dir(dir) else { return };
            for entry in entries.flatten() {
                let path = entry.path();
                if path.is_dir() {
                    scan(&path, depth + 1, out);
                } else if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
                    let lower = name.to_lowercase();
                    if lower.ends_with(".ttf") || lower.ends_with(".otf") {
                        out.push((lower, path.to_string_lossy().to_string()));
                    }
                }
            }
        }
        for root in roots {
            scan(std::path::Path::new(root), 0, &mut found);
        }
        let pick = |want: &[&str], weight: &str| -> Option<String> {
            for family in want {
                for (lower, path) in &found {
                    if lower.contains(family) && lower.contains(weight) && !lower.contains("italic") {
                        return Some(path.clone());
                    }
                }
            }
            None
        };
        let families = ["cantarell", "inter", "notosans-", "noto-sans", "ubuntu-r", "dejavusans"];
        if let Some(path) = pick(&families, "regular") {
            regular.push(path);
        }
        if let Some(path) = pick(&["cantarell", "inter", "notosans-", "noto-sans"], "semibold") {
            semibold.push(path);
        }
        if let Some(path) = pick(&["cantarell", "inter", "notosans-", "noto-sans"], "medium") {
            semibold.push(path);
        }
        if let Some(path) = pick(&["cantarell", "inter", "notosans-", "noto-sans"], "bold") {
            semibold.push(path);
        }
        if let Some(home) = std::env::var_os("HOME") {
            let mut local: Vec<(String, String)> = Vec::new();
            scan(&std::path::Path::new(&home).join(".local/share/fonts"), 0, &mut local);
            for (lower, path) in local {
                if lower.contains("inter") && lower.contains("regular") && regular.len() < 2 {
                    regular.push(path);
                }
            }
        }
    }
    vec![("ui-regular", regular), ("ui-semibold", semibold)]
}

fn load_system_fonts(ctx: egui::Context) {
    std::thread::spawn(move || {
        let mut fonts = egui::FontDefinitions::default();
        let mut loaded_any = false;
        for (family, paths) in font_candidates() {
            for path in paths {
                let bytes = std::fs::metadata(&path).ok().filter(|m| m.len() < 4 * 1024 * 1024).and_then(|_| std::fs::read(&path).ok());
                if let Some(bytes) = bytes {
                    fonts.font_data.insert(family.to_string(), std::sync::Arc::new(egui::FontData::from_owned(bytes)));
                    loaded_any = true;
                    break;
                }
            }
        }
        if !loaded_any {
            return;
        }
        if fonts.font_data.contains_key("ui-regular") {
            fonts
                .families
                .entry(egui::FontFamily::Proportional)
                .or_default()
                .insert(0, "ui-regular".to_string());
        }
        if fonts.font_data.contains_key("ui-semibold") {
            fonts
                .families
                .insert(egui::FontFamily::Name("semibold".into()), vec!["ui-semibold".to_string(), "ui-regular".to_string()]);
        } else if fonts.font_data.contains_key("ui-regular") {
            fonts
                .families
                .insert(egui::FontFamily::Name("semibold".into()), vec!["ui-regular".to_string()]);
        }
        ctx.set_fonts(fonts);
        ctx.request_repaint();
    });
}

#[derive(Clone, Default)]
pub struct DeviceRow {
    name: String,
    id: String,
    presence: String,
}

#[derive(Clone, Default)]
struct FolderCardRow {
    id: String,
    label: String,
    path: String,
    resolved_path: String,
    paused: bool,
    status: roosync::status::FolderStatus,
    summary: String,
    detail: String,
    conflict_count: usize,
    transfer: Option<roosync::transfers::TransferSnapshot>,
    peer_lines: Vec<PeerLine>,
    transfer_stale: bool,
    shared_remote_ids: Vec<String>,
    folder_type: String,
}

#[derive(Clone)]
struct PeerLine {
    peer: roosync::transfers::Peer,
    name: String,
    connected: bool,
}

fn transfer_stale_now(row: &FolderCardRow, now: i64) -> bool {
    row.transfer_stale || row.transfer.as_ref().map(|snapshot| snapshot.stale(now)).unwrap_or(true)
}

fn fresh_peer_lines(row: &FolderCardRow, now: i64) -> Vec<String> {
    let Some(snapshot) = &row.transfer else { return Vec::new() };
    row.peer_lines
        .iter()
        .map(|line| {
            roosync::transfers::fresh_peer_label(&line.peer, &line.name, &row.label, transfer_stale_now(row, now), row.paused, snapshot.transfer.sequence == row.status.sequence, line.connected)
        })
        .collect()
}

fn folder_freshly_confirmed(row: &FolderCardRow, now: i64) -> bool {
    if row.paused || transfer_stale_now(row, now) {
        return false;
    }
    let Some(snapshot) = &row.transfer else { return false };
    if snapshot.transfer.sequence != row.status.sequence || row.peer_lines.is_empty() {
        return false;
    }
    row.peer_lines.iter().all(|line| line.connected && line.peer.state == "confirmed")
}

#[derive(Clone, Default)]
struct UiState {
    setup: String,
    setup_detail: String,
    rows: Vec<DeviceRow>,
    peers: Vec<(String, bool, String)>,
    unshared: Vec<(String, String)>,
    agent_registered: bool,
    settings: roosync::settings::PersistedSettings,
    status_line: String,
    my_id: String,
    my_name: String,
    send_kbps: i64,
    recv_kbps: i64,
    local_announce: bool,
    relays: bool,
    gui_address: String,
    gui_tls: bool,
    has_battery: bool,
    firewall_blocked: bool,
    folders: Vec<FolderCardRow>,
    upload_bps: f64,
    download_bps: f64,
    conn_in_total: i64,
    conn_out_total: i64,
    pending_devices: Vec<(String, String)>,
    pending_folders: Vec<(String, String, String, String)>,
    activities: Vec<ActivityItem>,
    cache_stale: bool,
}

#[derive(Clone, PartialEq)]
struct ActivityItem {
    id: String,
    when: String,
    title: String,
    detail: String,
    action: Option<String>,
}

enum Command {
    Refresh,
    StartSync,
    SwitchProfile,
    SignInTailscale,
    InstallTailscale,
    GenerateInvite,
    GenerateQr,
    ReviewInvite(roosync::invite::Invite),
    ResolvePeer(String),
    Connect(roosync::invite::Invite),
    LoadFolderRows { canonical: String, display: String },
    ShareFolders { canonical: String, display: String, chosen: Vec<(roosync::pair::FolderRow, String)> },
    Rename { canonical: String, name: String },
    SetSpeed { upload: bool, kbps: i64 },
    ToggleSchedule(bool),
    SaveHours { start: i64, end: i64 },
    TogglePower(bool),
    ToggleLan(bool),
    ToggleLocalAnnounce(bool),
    ToggleRelays(bool),
    ToggleRegister(bool),
    RegisterLinks,
    SetMyName(String),
    QuickRefresh,
    OpenAdvanced,
    PickFolder,
    AllowFirewall,
    SyncAll,
    PauseFolder { id: String, paused: bool },
    RescanFolder(String),
    OpenFolder(String),
    LoadIgnores { id: String, label: String },
    SaveIgnores { id: String, text: String },
    LoadLogs,
    LoadConflicts { id: String, label: String, path: String },
    ResolveConflict { folder_id: String, folder_path: String, conflict: roosync::status::ConflictFile, choice: roosync::status::ConflictChoice },
    SetOrder { id: String, order: String },
    SetSaver { id: String, enabled: bool },
    Prioritize { id: String, file: String },
    SetConnectionMetered(Option<bool>),
    PickFileForFolder { id: String },
    EventsRefresh(String, Vec<ActivityItem>),
    SetActiveTransfersFolder(Option<String>),
    AcceptDevice { id: String, name: String },
    DismissDevice(String),
    AcceptFolder { id: String, label: String, offered_by: String, expected_path: Option<String> },
    DismissFolder { id: String, device: String },
    ScanResults(u64, HashMap<String, Vec<roosync::status::ConflictFile>>),
}

enum Event {
    State(Box<UiState>, bool),
    ReviewReady { invite: roosync::invite::Invite, warning: String },
    InviteCopied(String),
    FolderRows { canonical: String, display: String, rows: Vec<(roosync::pair::FolderRow, bool)> },
    Message(String),
    PickedFolder(String),
    FirewallStatus(bool),
    ConflictCounts(HashMap<String, Vec<roosync::status::ConflictFile>>, Vec<ActivityItem>),
    ConflictsLoaded { folder_id: String, label: String, files: Vec<roosync::status::ConflictFile> },
    ConflictResolved { folder_id: String, path: String },
    IgnoresLoaded { id: String, label: String, text: String },
    LogsLoaded(Vec<String>),
    QrReady { url: String, invite: roosync::invite::Invite },
}

struct WorkerCaches {
    ts: Option<Result<roosync::tailscale::TailscaleStatus, String>>,
    ts_fetched_at: Option<std::time::Instant>,
    scan_seqs: HashMap<String, i64>,
    in_flight_scans: std::collections::HashSet<String>,
    last_scan_at: HashMap<String, std::time::Instant>,
    conflict_counts: HashMap<String, usize>,
    conflict_paths: HashMap<String, std::collections::HashSet<String>>,
    totals: Option<(i64, i64, std::time::Instant)>,
    transfers: std::collections::HashMap<String, roosync::transfers::TransferSnapshot>,
    active_transfers_folder: Option<String>,
    last_display_cache_sig: Option<String>,
    profile_gen: u64,
    last_pending_identity: String,
    last_pending_devices: Vec<(String, String)>,
    last_pending_folders: Vec<(String, String, String, String)>,
    activities: Vec<ActivityItem>,
    activity_ids: std::collections::HashSet<String>,
}


fn reset_profile_caches(caches: &mut WorkerCaches) {
    caches.profile_gen = caches.profile_gen.wrapping_add(1);
    caches.totals = None;
    caches.transfers.clear();
    caches.activities.clear();
    caches.activity_ids.clear();
    caches.conflict_counts.clear();
    caches.conflict_paths.clear();
    caches.scan_seqs.clear();
    caches.in_flight_scans.clear();
    caches.last_scan_at.clear();
    caches.last_display_cache_sig = None;
    caches.last_pending_identity.clear();
    caches.last_pending_devices.clear();
    caches.last_pending_folders.clear();
}

fn sync_profile_identity(caches: &mut WorkerCaches, identity: &str) {
    if identity.is_empty() || caches.last_pending_identity == identity {
        return;
    }
    reset_profile_caches(caches);
    caches.last_pending_identity = identity.to_string();
}

fn apply_display_cache(mut state: UiState, caches: &mut WorkerCaches) -> UiState {
    let Some(identity) = roosync::syncconfig::local_device_id_from_config() else {
        reset_profile_caches(caches);
        return state;
    };
    let identity = roosync::pair::canonical_of(&identity);
    if identity.is_empty() {
        reset_profile_caches(caches);
        return state;
    }
    sync_profile_identity(caches, &identity);
    state.activities = caches.activities.clone();
    let profile = roosync::syncconfig::syncthing_config_path().unwrap_or_default();
    let Some(cache) = roosync::transfers::load_display_cache(&profile, &identity) else { return state };
    state.cache_stale = true;
    state.folders = cache
        .folders
        .iter()
        .map(|folder| {
            let transfer = cache.transfers.get(&folder.id).cloned().map(|mut snapshot| {
                if snapshot.stale_reason.is_none() {
                    snapshot.stale_reason = Some("Reconnecting; showing the last known state".into());
                }
                caches.transfers.insert(folder.id.clone(), snapshot.clone());
                snapshot
            });
            let status = roosync::status::FolderStatus::default();
            let peer_lines = transfer
                .as_ref()
                .map(|snapshot| {
                    snapshot
                        .transfer
                        .peers
                        .iter()
                        .map(|peer| {
                            let canonical = roosync::pair::canonical_of(&peer.device_id);
                            let name = cache.peer_names.get(&canonical).cloned().unwrap_or_else(|| canonical.chars().take(7).collect());
                            PeerLine { peer: peer.clone(), name, connected: false }
                        })
                        .collect()
                })
                .unwrap_or_default();
            FolderCardRow {
                id: folder.id.clone(),
                label: folder.label.clone(),
                path: folder.path.clone(),
                resolved_path: folder.resolved_path.clone(),
                paused: folder.paused,
                summary: "Unknown".into(),
                detail: "Reconnecting; showing the last known state".into(),
                peer_lines,
                transfer,
                transfer_stale: true,
                shared_remote_ids: Vec::new(),
                folder_type: folder.folder_type.clone(),
                status,
                conflict_count: caches.conflict_counts.get(&folder.id).copied().unwrap_or(0),
            }
        })
        .collect();
    state
}

fn save_display_cache(state: &UiState, caches: &mut WorkerCaches) {
    let profile = roosync::syncconfig::syncthing_config_path().unwrap_or_default();
    let identity = roosync::pair::canonical_of(&state.my_id);
    if profile.is_empty() || identity.is_empty() {
        return;
    }
    let folders: Vec<roosync::transfers::CachedFolder> = state
        .folders
        .iter()
        .map(|folder| roosync::transfers::CachedFolder {
            id: folder.id.clone(),
            label: folder.label.clone(),
            path: folder.path.clone(),
            resolved_path: folder.resolved_path.clone(),
            paused: folder.paused,
            folder_type: folder.folder_type.clone(),
        })
        .collect();
    let peer_names: HashMap<String, String> = state
        .folders
        .iter()
        .flat_map(|folder| {
            folder.peer_lines.iter().map(|line| {
                (roosync::pair::canonical_of(&line.peer.device_id), line.name.clone())
            }).collect::<Vec<_>>()
        })
        .collect();
    let mut sig_transfers: Vec<(&String, &roosync::transfers::Transfers, &Option<String>)> = caches
        .transfers
        .iter()
        .map(|(k, v)| (k, &v.transfer, &v.stale_reason))
        .collect();
    sig_transfers.sort_by(|a, b| a.0.cmp(b.0));
    let mut sorted_names: Vec<(&String, &String)> = peer_names.iter().collect();
    sorted_names.sort_by(|a, b| a.0.cmp(b.0));
    let sig = serde_json::to_string(&(&identity, &profile, &folders, &sorted_names, &sig_transfers)).ok();
    if sig.is_some() && caches.last_display_cache_sig == sig {
        return;
    }
    let cache = roosync::transfers::DisplayCache {
        identity,
        profile: profile.clone(),
        folders,
        transfers: caches.transfers.clone(),
        peer_names,
    };
    if roosync::transfers::save_display_cache(&profile, &cache) {
        caches.last_display_cache_sig = sig;
    }
}

fn build_state(caches: &mut WorkerCaches, full: bool) -> UiState {
    let mut state = UiState {
        settings: roosync::settings::load_settings().unwrap_or_default(),
        has_battery: roosync::power::has_battery(),
        ..Default::default()
    };
    state.agent_registered = roosync::register::agent_registered();
    let client = match roosync::syncconfig::open_cached_syncthing() {
        Ok(c) => c,
        Err(e) => {
            state.setup = "down".into();
            state.status_line = e;
            return apply_display_cache(state, caches);
        }
    };
    let snapshot = match roosync::pair::fetch_snapshot(&client) {
        Ok(s) => s,
        Err(roosync::pair::SnapshotError::NotFound) => {
            reset_profile_caches(caches);
            state.setup = "stock".into();
            state.status_line = "this profile runs a stock syncthing without the RooSync extension".into();
            return state;
        }
        Err(roosync::pair::SnapshotError::Transport(e)) => {
            roosync::syncconfig::invalidate_config_cache();
            state.setup = "down".into();
            state.status_line = e;
            return apply_display_cache(state, caches);
        }
    };
    let snapshot_identity = roosync::pair::canonical_of(&snapshot.my_id);
    if snapshot_identity.is_empty() {
        reset_profile_caches(caches);
    } else {
        sync_profile_identity(caches, &snapshot_identity);
    }
    roosync::transfers::report_current_network_with_start(&client, false, Some(&snapshot.start_time));
    let ts_running = matches!(&caches.ts, Some(Ok(ts)) if ts.backend_state == "Running");
    let ts_ttl = if ts_running {
        std::time::Duration::from_secs(45)
    } else {
        std::time::Duration::from_secs(2)
    };
    let ts_stale = caches
        .ts_fetched_at
        .map(|at| at.elapsed() >= ts_ttl)
        .unwrap_or(true);
    if caches.ts.is_none() || (full && ts_stale) {
        caches.ts_fetched_at = Some(std::time::Instant::now());
        caches.ts = Some(roosync::tailscale::tailscale_state());
    }
    if let Some(ts_result) = &caches.ts {
        match ts_result {
            Err(e) if roosync::tailscale::tailscale_missing(e) => {
                state.setup = "no-tailscale".into();
                state.status_line = e.clone();
            }
            Err(e) => {
                if state.status_line.is_empty() {
                    state.status_line = e.clone();
                }
            }
            Ok(ts) => {
                if ts.backend_state != "Running" {
                    state.setup = "sign-in".into();
                    state.setup_detail = ts.backend_state.clone();
                } else if state.setup.is_empty() {
                    state.setup = "ready".into();
                }
                for peer in ts.peers.values() {
                    let name = if peer.host_name.is_empty() {
                        peer.dns_name.trim_end_matches('.').to_string()
                    } else {
                        peer.host_name.clone()
                    };
                    let address = peer.tailscale_ips.first().cloned().unwrap_or_default();
                    state.peers.push((name, peer.online, address));
                }
                state.peers.sort();
            }
        }
    }
    let mut connected: HashMap<String, bool> = HashMap::new();
    let mut conn_types: HashMap<String, String> = HashMap::new();
    if let Some(obj) = snapshot.connections.get("connections").and_then(|c| c.as_object()) {
        for (k, v) in obj {
            connected.insert(k.clone(), v.get("connected").and_then(|x| x.as_bool()).unwrap_or(false));
            if let Some(t) = v.get("type").and_then(|x| x.as_str()) {
                if !t.is_empty() {
                    conn_types.insert(k.clone(), t.to_string());
                }
            }
        }
    }
    let total_in = snapshot.connections.get("total").and_then(|t| t.get("inBytesTotal")).and_then(|x| x.as_i64()).unwrap_or(0);
    let total_out = snapshot.connections.get("total").and_then(|t| t.get("outBytesTotal")).and_then(|x| x.as_i64()).unwrap_or(0);
    state.conn_in_total = total_in;
    state.conn_out_total = total_out;
    if let Some((pin, pout, at)) = caches.totals {
        let dt = at.elapsed().as_secs_f64().max(0.1);
        state.download_bps = ((total_in - pin).max(0) as f64) / dt;
        state.upload_bps = ((total_out - pout).max(0) as f64) / dt;
    }
    caches.totals = Some((total_in, total_out, std::time::Instant::now()));
    let mut last_seen: HashMap<String, i64> = HashMap::new();
    if let Some(obj) = snapshot.device_stats.as_object() {
        for (k, val) in obj {
            if let Some(raw) = val.get("lastSeen").and_then(|x| x.as_str()) {
                if !raw.starts_with("1970-01-01") {
                    if let Ok(secs) = roosync::status::parse_rfc3339_seconds(raw) {
                        last_seen.insert(k.clone(), secs);
                    }
                }
            }
        }
    }
    state.my_id = snapshot.my_id.clone();
    let now = roosync::status::now_seconds();
    for device in &snapshot.devices {
        if device.device_id == snapshot.my_id {
            state.my_name = device.name.clone();
            continue;
        }
        let canonical = roosync::pair::canonical_of(&device.device_id);
        if canonical.is_empty() {
            continue;
        }
        let presence = roosync::status::device_presence_with_type(&device.device_id, &connected, &conn_types, &last_seen, now);
        let short_id: String = canonical.chars().filter(|c| *c != '-').take(14).collect();
        state.rows.push(DeviceRow {
            name: if device.name.is_empty() { short_id } else { device.name.clone() },
            id: canonical,
            presence,
        });
    }
    for row in &state.rows {
        let shared_any = snapshot.folders.iter().any(|f| {
            f.devices.iter().any(|d| roosync::pair::canonical_of(&d.device_id) == row.id)
        });
        if !shared_any {
            state.unshared.push((row.id.clone(), row.name.clone()));
        }
    }
    state.send_kbps = snapshot.options.max_send_kbps;
    state.recv_kbps = snapshot.options.max_recv_kbps;
    state.local_announce = snapshot.options.local_announce_enabled;
    state.relays = snapshot.options.relays_enabled;
    if let Ok(config) = roosync::syncconfig::load_local_gui_config() {
        state.gui_address = config.address.clone();
        state.gui_tls = config.tls;
    }
    let pause_reason = roosync::settings::policy_pause_reason(&state.settings);
    let device_configs: Vec<roosync::pair::DeviceConfig> = snapshot
        .devices
        .iter()
        .map(|d| roosync::pair::DeviceConfig {
            device_id: d.device_id.clone(),
            name: d.name.clone(),
            addresses: d.addresses.clone(),
            allowed_networks: d.allowed_networks.clone(),
            untrusted: d.untrusted,
            raw: serde_json::Value::Null,
        })
        .collect();
    let device_name: HashMap<String, String> = snapshot
        .devices
        .iter()
        .map(|d| (roosync::pair::canonical_of(&d.device_id), d.name.clone()))
        .collect();
    for folder in &snapshot.folders {
        let entry = roosync::pair::FolderEntry {
            id: folder.id.clone(),
            label: folder.label.clone(),
            path: folder.path.clone(),
            resolved_path: folder.resolved_path.clone(),
            folder_type: folder.folder_type.clone(),
            devices: folder.devices.iter().map(|d| d.device_id.clone()).collect(),
        };
        let status = folder
            .status
            .as_ref()
            .map(|st| roosync::status::FolderStatus {
                state: st.state.clone(),
                need_files: st.need_files,
                need_bytes: st.need_bytes,
                pull_errors: st.pull_errors,
                state_changed: st.state_changed.clone(),
                global_bytes: st.global_bytes,
                in_sync_bytes: st.in_sync_bytes,
                sequence: st.sequence,
            })
            .unwrap_or_default();
        let paused = folder.paused || status.state == "paused";
        let detail = roosync::status::folder_detail(paused, &entry, &status, &device_configs, &connected, &pause_reason, now, &snapshot.my_id);
        let label = if folder.label.is_empty() { folder.id.clone() } else { folder.label.clone() };
        state.folders.push(FolderCardRow {
            id: folder.id.clone(),
            label,
            path: folder.path.clone(),
            resolved_path: folder.resolved_path.clone(),
            paused,
            summary: status.summary(),
            detail,
            status,
            conflict_count: caches.conflict_counts.get(&folder.id).copied().unwrap_or(0),
            transfer: None,
            peer_lines: Vec::new(),
            transfer_stale: false,
            shared_remote_ids: folder
                .devices
                .iter()
                .map(|d| roosync::pair::canonical_of(&d.device_id))
                .filter(|id| !id.is_empty() && *id != roosync::pair::canonical_of(&snapshot.my_id))
                .collect(),
            folder_type: folder.folder_type.clone(),
        });
    }
    if let Some(pending_map) = &snapshot.pending_devices {
        let mut pending_devices: Vec<(String, String)> = pending_map
            .iter()
            .map(|(id, pd)| (id.clone(), pd.name.clone()))
            .collect();
        pending_devices.sort();
        caches.last_pending_devices = pending_devices.clone();
        state.pending_devices = pending_devices;
    } else {
        state.pending_devices = caches.last_pending_devices.clone();
    }
    if let Some(pending_map) = &snapshot.pending_folders {
        let mut pending_folders: Vec<(String, String, String, String)> = Vec::new();
        if let Err(message) = snapshot.check_offer_ids() {
            state.status_line = message.into();
            caches.last_pending_folders.clear();
        } else {
            for (fid, pf) in pending_map {
                for (dev, offer) in &pf.offered_by {
                    let canonical = roosync::pair::canonical_of(dev);
                    let name = device_name.get(&canonical).cloned().unwrap_or_default();
                    let display = if name.is_empty() { dev.clone() } else { name };
                    pending_folders.push((fid.clone(), offer.label.clone(), display, dev.clone()));
                }
            }
            pending_folders.sort();
            caches.last_pending_folders = pending_folders.clone();
        }
        state.pending_folders = pending_folders;
    } else {
        state.pending_folders = caches.last_pending_folders.clone();
    }
    let now = roosync::status::now_seconds();
    let connected_canonical: std::collections::HashSet<String> = connected
        .iter()
        .filter(|(_, online)| **online)
        .map(|(id, _)| roosync::pair::canonical_of(id))
        .collect();
    let embedded_transfers: HashMap<String, Option<roosync::transfers::Transfers>> = snapshot
        .folders
        .iter()
        .map(|folder| (folder.id.clone(), folder.transfer.clone()))
        .collect();
    for row in &mut state.folders {
        let want_full_queue = caches.active_transfers_folder.as_deref() == Some(row.id.as_str());
        let fetched = if !want_full_queue {
            if let Some(Some(transfer)) = embedded_transfers.get(&row.id) {
                Ok(transfer.clone())
            } else {
                roosync::transfers::fetch(&client, &row.id)
            }
        } else {
            roosync::transfers::fetch(&client, &row.id)
        };
        let snapshot = match fetched {
            Ok(transfer) => {
                let stale_reason = if transfer.sequence != row.status.sequence {
                    Some("Changed while reading".to_string())
                } else {
                    None
                };
                let snapshot = roosync::transfers::TransferSnapshot {
                    transfer,
                    fetched_at: now,
                    stale_reason,
                };
                caches.transfers.insert(row.id.clone(), snapshot.clone());
                Some(snapshot)
            }
            Err(error) => caches.transfers.get(&row.id).cloned().map(|mut snapshot| {
                snapshot.stale_reason = Some(error);
                caches.transfers.insert(row.id.clone(), snapshot.clone());
                snapshot
            }),
        };
        row.transfer_stale = snapshot.as_ref().map(|snap| snap.stale(now)).unwrap_or(false);
        row.peer_lines = snapshot
            .as_ref()
            .map(|snap| {
                snap.transfer
                    .peers
                    .iter()
                    .map(|peer| {
                        let canonical = roosync::pair::canonical_of(&peer.device_id);
                        let name = device_name.get(&canonical).cloned().filter(|n| !n.is_empty()).unwrap_or_else(|| canonical.chars().take(7).collect());
                        PeerLine {
                            peer: peer.clone(),
                            name,
                            connected: connected_canonical.contains(&canonical),
                        }
                    })
                    .collect()
            })
            .unwrap_or_default();
        row.transfer = snapshot;
    }
    let live_folder_ids: std::collections::HashSet<String> = state.folders.iter().map(|row| row.id.clone()).collect();
    caches.transfers.retain(|id, _| live_folder_ids.contains(id));
    caches.conflict_counts.retain(|id, _| live_folder_ids.contains(id));
    state.activities = caches.activities.clone();
    save_display_cache(&state, caches);
    state
}

fn maybe_scan_folders(state: &UiState, caches: &mut WorkerCaches, self_tx: &mpsc::Sender<Command>) {
    let mut pending = Vec::new();
    for f in &state.folders {
        if f.status.syncing() || caches.in_flight_scans.contains(&f.id) {
            continue;
        }
        let seq = f.status.sequence;
        let prev_seq = caches.scan_seqs.get(&f.id).copied().unwrap_or(-1);
        if prev_seq == seq {
            continue;
        }
        if prev_seq >= 0 {
            if let Some(prev_at) = caches.last_scan_at.get(&f.id) {
                if prev_at.elapsed() < std::time::Duration::from_secs(10) {
                    continue;
                }
            }
        }
        caches.scan_seqs.insert(f.id.clone(), seq);
        if !f.resolved_path.is_empty() {
            caches.in_flight_scans.insert(f.id.clone());
            pending.push((f.id.clone(), f.resolved_path.clone()));
        }
    }
    if pending.is_empty() {
        return;
    }
    let cmd = self_tx.clone();
    let scan_gen = caches.profile_gen;
    std::thread::spawn(move || {
        let mut out = HashMap::new();
        for (id, path) in pending {
            out.insert(id, roosync::status::scan_conflicts(&path));
        }
        let _ = cmd.send(Command::ScanResults(scan_gen, out));
    });
}

fn emit_state(caches: &mut WorkerCaches, tx: &mpsc::Sender<Event>, ctx: &egui::Context, self_tx: &mpsc::Sender<Command>, full: bool, quick: bool) {
    let state = build_state(caches, full);
    maybe_scan_folders(&state, caches, self_tx);
    let _ = tx.send(Event::State(Box::new(state), quick));
    ctx.request_repaint();
}

fn emit_action_state(caches: &mut WorkerCaches, tx: &mpsc::Sender<Event>, ctx: &egui::Context, self_tx: &mpsc::Sender<Command>, err: Option<String>) {
    let state = build_state(caches, false);
    maybe_scan_folders(&state, caches, self_tx);
    let _ = tx.send(Event::State(Box::new(state), false));
    if let Some(e) = err {
        let _ = tx.send(Event::Message(e));
    }
    ctx.request_repaint();
}

const EVENT_FILTER: &str = "StateChanged,FolderSummary,DeviceConnected,DeviceDisconnected,ConfigSaved,PendingDevicesChanged,PendingFoldersChanged,ItemFinished,FolderErrors,RemoteIndexUpdated,FolderCompletion,LocalIndexUpdated";

fn parse_event_ids(data: &[u8]) -> Vec<i64> {
    let Ok(events) = serde_json::from_slice::<Vec<serde_json::Value>>(data) else { return Vec::new() };
    events.iter().filter_map(|e| e.get("id").and_then(|x| x.as_i64())).collect()
}

fn event_activities(data: &[u8]) -> Vec<ActivityItem> {
    let Ok(events) = serde_json::from_slice::<Vec<serde_json::Value>>(data) else { return Vec::new() };
    let mut out = Vec::new();
    for event in events {
        let id = event.get("id").and_then(|v| v.as_i64()).unwrap_or(0);
        let kind = event.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let when = event.get("time").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let empty = serde_json::json!({});
        let data = event.get("data").filter(|v| v.is_object()).unwrap_or(&empty);
        let text = |key: &str| data.get(key).and_then(|v| v.as_str()).unwrap_or("").to_string();
        let number = |key: &str| data.get(key).and_then(|v| v.as_i64()).unwrap_or(0);
        let folder = text("folder");
        let (title, detail, action) = match kind {
            "ItemFinished" => {
                let item = text("item");
                let error = text("error");
                let item_name = if item.is_empty() { "a file".to_string() } else { item.clone() };
                if !error.is_empty() {
                    (format!("Could not sync {}", item_name), error, Some(format!("Open folder:{}", folder)))
                } else if text("action") == "delete" {
                    (format!("Removed {}", item_name), format!("Finished in {}.", folder), Some(format!("Open folder:{}", folder)))
                } else if text("type") == "file" {
                    (format!("Copied {}", item_name), format!("Finished in {}.", folder), Some(format!("Open folder:{}", folder)))
                } else {
                    (format!("Updated {}", item_name), format!("Finished in {}.", folder), Some(format!("Open folder:{}", folder)))
                }
            }
            "FolderErrors" => ("Folder needs attention".to_string(), format!("Review errors in {}.", folder), Some(format!("Open folder:{}", folder))),
            "FolderCompletion" => {
                let items = number("needItems");
                let deletes = number("needDeletes");
                if items <= 0 && deletes <= 0 {
                    continue;
                }
                let device = text("device");
                let mut parts = Vec::new();
                if items > 0 {
                    parts.push(format!("{} item{}", items, if items == 1 { "" } else { "s" }));
                }
                if deletes > 0 {
                    parts.push(format!("{} deletion{}", deletes, if deletes == 1 { "" } else { "s" }));
                }
                (format!("{} is receiving", if device.is_empty() { "A device" } else { &device }), format!("{} pending in {}.", parts.join(" and "), folder), Some(format!("Open folder:{}", folder)))
            }
            "LocalIndexUpdated" => {
                let files = number("files").max(number("items"));
                if files <= 0 {
                    continue;
                }
                (format!("This computer indexed {} change{}", files, if files == 1 { "" } else { "s" }), format!("Changes in {} were indexed.", folder), None)
            }
            "RemoteIndexUpdated" => {
                let files = number("files").max(number("items"));
                if files <= 0 {
                    continue;
                }
                (format!("A device sent {} change{}", files, if files == 1 { "" } else { "s" }), format!("Incoming changes for {}.", folder), Some(format!("Open folder:{}", folder)))
            }
            _ => continue,
        };
        out.push(ActivityItem {
            id: format!("event-{}", id),
            when,
            title,
            detail,
            action,
        });
    }
    out
}

fn watch_events(self_tx: mpsc::Sender<Command>) {
    loop {
        let client = match roosync::syncconfig::open_cached_syncthing() {
            Ok(c) => c,
            Err(_) => {
                std::thread::sleep(std::time::Duration::from_secs(3));
                continue;
            }
        };
        let event_identity = match roosync::pair::get_system_status(&client) {
            Ok(status) => roosync::pair::canonical_of(&status.my_id),
            Err(_) => {
                std::thread::sleep(std::time::Duration::from_secs(3));
                continue;
            }
        };
        if event_identity.is_empty() {
            std::thread::sleep(std::time::Duration::from_secs(3));
            continue;
        }
        let seed_path = format!("/rest/events?since=0&limit=1&timeout=0&events={}", EVENT_FILTER);
        let mut since: i64 = match client.do_request_timeout("GET", &seed_path, None, std::time::Duration::from_secs(10)) {
            Ok(data) => parse_event_ids(&data).into_iter().max().unwrap_or(0),
            Err(_) => {
                std::thread::sleep(std::time::Duration::from_secs(3));
                continue;
            }
        };
        loop {
            match roosync::syncconfig::open_cached_syncthing() {
                Ok(current) if std::sync::Arc::ptr_eq(&current, &client) => {}
                _ => break,
            }
            let path = format!("/rest/events?since={}&timeout=25&events={}", since, EVENT_FILTER);
            match client.do_request_timeout("GET", &path, None, std::time::Duration::from_secs(30)) {
                Ok(data) => {
                    let ids = parse_event_ids(&data);
                    if let Some(last) = ids.iter().max() {
                        since = *last;
                        let mut activity_items = event_activities(&data);
                        std::thread::sleep(std::time::Duration::from_millis(750));
                        let drain_path = format!("/rest/events?since={}&timeout=0&events={}", since, EVENT_FILTER);
                        if let Ok(extra) = client.do_request_timeout("GET", &drain_path, None, std::time::Duration::from_secs(5)) {
                            activity_items.extend(event_activities(&extra));
                            if let Some(newer) = parse_event_ids(&extra).into_iter().max() {
                                since = newer;
                            }
                        }
                        let _ = self_tx.send(Command::EventsRefresh(event_identity.clone(), activity_items));
                    }
                }
                Err(_) => {
                    std::thread::sleep(std::time::Duration::from_secs(3));
                    break;
                }
            }
        }
    }
}

fn spawn_firewall_check(tx: mpsc::Sender<Event>, ctx: egui::Context) {
    std::thread::spawn(move || {
        let exists = roosync::engine::engine_binary()
            .map(|bin| roosync::firewall::engine_rule_exists(&bin))
            .unwrap_or(true);
        let _ = tx.send(Event::FirewallStatus(exists));
        ctx.request_repaint();
    });
}

fn open_in_file_manager(path: &str) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    let mut command = {
        let mut c = std::process::Command::new("explorer");
        c.arg(path);
        c
    };
    #[cfg(target_os = "macos")]
    let mut command = {
        let mut c = std::process::Command::new("open");
        c.arg(path);
        c
    };
    #[cfg(all(unix, not(target_os = "macos")))]
    let mut command = {
        let mut c = std::process::Command::new("xdg-open");
        c.arg(path);
        c
    };
    command
        .spawn()
        .map(|_| ())
        .map_err(|e| format!("could not open the folder: {}", e))
}

fn open_review_checks(invite: &roosync::invite::Invite) -> Result<String, String> {
    let client = roosync::syncconfig::open_cached_syncthing()?;
    roosync::pair::refuse_self_invite(&client, invite)?;
    let mut warning = String::new();
    if let Ok(existing) = client.do_request("GET", &roosync::pair::device_config_path(&invite.id), None) {
        if let Ok(value) = serde_json::from_slice::<serde_json::Value>(&existing) {
            let mut facts = Vec::new();
            if value.get("autoAcceptFolders").and_then(|v| v.as_bool()).unwrap_or(false) {
                facts.push("auto-accept folders is on for this existing device, so folders it offers may be accepted automatically");
            }
            if value.get("introducer").and_then(|v| v.as_bool()).unwrap_or(false) {
                facts.push("introducer is on for this existing device, so devices it introduces are added automatically");
            }
            if !facts.is_empty() {
                warning = format!("Note: {}.", facts.join("; "));
            }
        }
    }
    Ok(warning)
}

fn load_folder_rows_payload(canonical: &str) -> Result<Vec<(roosync::pair::FolderRow, bool)>, String> {
    let client = roosync::syncconfig::open_cached_syncthing()?;
    let folders = roosync::pair::list_folders(&client)?;
    let rows = roosync::pair::folder_rows(&folders, canonical);
    let device = roosync::pair::get_device_config(&client, canonical).ok();
    let untrusted = device.map(|d| d.untrusted).unwrap_or(false);
    let chosen_probe: Vec<roosync::pair::FolderRow> = rows.iter().filter(|r| !r.shared).cloned().collect();
    let needing = roosync::pair::folders_needing_passwords(&client, &chosen_probe).unwrap_or_default();
    Ok(rows
        .into_iter()
        .map(|r| {
            let needs = untrusted && needing.contains(&r.key);
            (r, needs)
        })
        .collect())
}

fn worker(rx: mpsc::Receiver<Command>, tx: mpsc::Sender<Event>, ctx: egui::Context, self_tx: mpsc::Sender<Command>) {
    let mut caches = WorkerCaches {
        ts: None,
        ts_fetched_at: None,
        scan_seqs: HashMap::new(),
        in_flight_scans: std::collections::HashSet::new(),
        last_scan_at: HashMap::new(),
        conflict_counts: HashMap::new(),
        conflict_paths: HashMap::new(),
        totals: None,
        transfers: HashMap::new(),
        active_transfers_folder: None,
        last_display_cache_sig: None,
        profile_gen: 0,
        last_pending_identity: String::new(),
        last_pending_devices: Vec::new(),
        last_pending_folders: Vec::new(),
        activities: Vec::new(),
        activity_ids: std::collections::HashSet::new(),
    };
    let send = |tx: &mpsc::Sender<Event>, event: Event| {
        let _ = tx.send(event);
        ctx.request_repaint();
    };
    let merge_activities = |caches: &mut WorkerCaches, items: Vec<ActivityItem>| {
        for item in items {
            if caches.activity_ids.insert(item.id.clone()) {
                caches.activities.insert(0, item);
            }
        }
        if caches.activities.len() > 30 {
            for old in caches.activities.split_off(30) {
                caches.activity_ids.remove(&old.id);
            }
        }
    };
    let mut pending_cmd: Option<Command> = None;
    loop {
        let command = match pending_cmd.take() {
            Some(c) => c,
            None => match rx.recv() {
                Ok(c) => c,
                Err(_) => break,
            },
        };
        match command {
            Command::Refresh | Command::QuickRefresh | Command::EventsRefresh(_, _) => {
                let mut full = matches!(command, Command::Refresh);
                let mut quick = !full;
                let mut event_batches: Vec<(String, Vec<ActivityItem>)> = Vec::new();
                if let Command::EventsRefresh(origin, items) = command {
                    event_batches.push((origin, items));
                }
                while let Ok(next) = rx.try_recv() {
                    match next {
                        Command::Refresh => {
                            full = true;
                            quick = false;
                        }
                        Command::QuickRefresh => {}
                        Command::EventsRefresh(origin, items) => event_batches.push((origin, items)),
                        other => {
                            pending_cmd = Some(other);
                            break;
                        }
                    }
                }
                let mut state = build_state(&mut caches, full);
                let current_identity = roosync::pair::canonical_of(&state.my_id);
                if !event_batches.is_empty() && !current_identity.is_empty() {
                    let mut merged = false;
                    for (origin, items) in event_batches {
                        if origin == current_identity {
                            merge_activities(&mut caches, items);
                            merged = true;
                        }
                    }
                    if merged {
                        state.activities = caches.activities.clone();
                    }
                }
                maybe_scan_folders(&state, &mut caches, &self_tx);
                send(&tx, Event::State(Box::new(state), quick));
            }
            Command::SetActiveTransfersFolder(folder_id) => {
                let opening = folder_id.is_some() && caches.active_transfers_folder != folder_id;
                caches.active_transfers_folder = folder_id;
                if opening {
                    emit_state(&mut caches, &tx, &ctx, &self_tx, false, true);
                }
            }
            Command::ScanResults(scan_gen, map) => {
                if scan_gen != caches.profile_gen || caches.last_pending_identity.is_empty() {
                    continue;
                }
                let now = std::time::Instant::now();
                for (id, files) in &map {
                    caches.in_flight_scans.remove(id);
                    caches.last_scan_at.insert(id.clone(), now);
                    caches.conflict_counts.insert(id.clone(), files.len());
                    let had_baseline = caches.conflict_paths.contains_key(id);
                    let known = caches.conflict_paths.entry(id.clone()).or_default();
                    let current: std::collections::HashSet<String> = files.iter().map(|file| file.path.clone()).collect();
                    for file in files {
                        if had_baseline && !known.contains(&file.path) {
                            let activity_id = format!("conflict:{}:{}", id, file.path);
                            if caches.activity_ids.insert(activity_id.clone()) {
                                caches.activities.insert(0, ActivityItem {
                                    id: activity_id,
                                    when: chrono::Local::now().to_rfc3339(),
                                    title: format!("Conflict in {}", file.original_path.rsplit('/').next().unwrap_or(&file.name)),
                                    detail: format!("Review both versions in {}.", id),
                                    action: Some(format!("Review conflicts:{}", id)),
                                });
                            }
                        }
                    }
                    *known = current;
                }
                if caches.activities.len() > 30 {
                    for old in caches.activities.split_off(30) {
                        caches.activity_ids.remove(&old.id);
                    }
                }
                send(&tx, Event::ConflictCounts(map, caches.activities.clone()));
            }
            Command::StartSync => {
                let message = roosync::engine::ensure_engine_running().err().unwrap_or_default();
                let state = build_state(&mut caches, false);
                let down = state.setup == "down";
                maybe_scan_folders(&state, &mut caches, &self_tx);
                send(&tx, Event::State(Box::new(state), false));
                if !message.is_empty() && down {
                    send(&tx, Event::Message(message));
                }
            }
            Command::SwitchProfile => {
                reset_profile_caches(&mut caches);
                caches.active_transfers_folder = None;
                let tx2 = tx.clone();
                let ctx2 = ctx.clone();
                let self2 = self_tx.clone();
                std::thread::spawn(move || {
                    let mut message = String::new();
                    if let Ok(client) = roosync::syncconfig::open_local_syncthing() {
                        let config_path = roosync::syncconfig::syncthing_config_path().unwrap_or_default();
                        let home = std::path::Path::new(&config_path)
                            .parent()
                            .map(|p| p.to_string_lossy().to_string())
                            .unwrap_or_default();
                        let _ = roosync::engine::shutdown_via_rest(&client);
                        if let Ok(config) = roosync::syncconfig::load_local_gui_config() {
                            roosync::engine::wait_for_port_free(&config, 30);
                        }
                        if !roosync::engine::engine_process_pids(&home).is_empty() {
                            roosync::engine::wait_for_engine_exit(&home, 20);
                        }
                        if !roosync::engine::engine_process_pids(&home).is_empty() {
                            message = "the running syncthing did not stop when asked through its own REST; refusing to start a second daemon on the same profile".into();
                        } else if let Err(e) = roosync::engine::start_engine(&home) {
                            message = e;
                        }
                    }
                    roosync::syncconfig::invalidate_config_cache();
                    if !message.is_empty() {
                        let _ = tx2.send(Event::Message(message));
                        ctx2.request_repaint();
                    } else {
                        let _ = self2.send(Command::Refresh);
                    }
                });
            }
            Command::SignInTailscale => {
                #[cfg(target_os = "linux")]
                {
                    if let Ok(binary) = roosync::syncconfig::find_binary(&roosync::tailscale::tailscale_binary_candidates()) {
                        let url = roosync::register::tailscale_login_url(&binary, &["login"])
                            .or_else(|_| roosync::register::tailscale_login_url(&binary, &["up"]))
                            .unwrap_or_default();
                        if !url.is_empty() {
                            let _ = roosync::tailscale::open_url(&url);
                        }
                    }
                }
                #[cfg(target_os = "macos")]
                {
                    let _ = std::process::Command::new("open").args(["-a", "Tailscale"]).spawn();
                }
                #[cfg(target_os = "windows")]
                {
                    let signin: Result<(), String> = (|| {
                        let binary = roosync::syncconfig::find_binary(&roosync::tailscale::tailscale_binary_candidates())?;
                        let ipn = std::path::Path::new(&binary).with_file_name("tailscale-ipn.exe");
                        if !ipn.exists() {
                            return Err(format!("the Tailscale app is missing at {}", ipn.display()));
                        }
                        std::process::Command::new(&ipn)
                            .spawn()
                            .map(|_| ())
                            .map_err(|e| format!("could not open the Tailscale app: {}", e))
                    })();
                    if let Err(e) = signin {
                        send(&tx, Event::Message(e));
                        continue;
                    }
                }
                caches.ts = None;
                caches.ts_fetched_at = None;
                emit_state(&mut caches, &tx, &ctx, &self_tx, true, false);
            }
            Command::InstallTailscale => {
                let _ = roosync::tailscale::open_url(roosync::tailscale::tailscale_download_url());
                send(&tx, Event::Message("The Tailscale download page is open. This window updates when Tailscale is ready.".into()));
            }
            Command::AllowFirewall => {
                let tx2 = tx.clone();
                let ctx2 = ctx.clone();
                let self2 = self_tx.clone();
                std::thread::spawn(move || {
                    let outcome = roosync::engine::engine_binary()
                        .map_err(|e| e.to_string())
                        .and_then(|bin| roosync::firewall::request_allow_rule(&bin).map(|_| bin));
                    match outcome {
                        Ok(bin) => {
                            let exists = roosync::firewall::engine_rule_exists(&bin);
                            let _ = tx2.send(Event::FirewallStatus(exists));
                            ctx2.request_repaint();
                            let _ = self2.send(Command::QuickRefresh);
                        }
                        Err(e) => {
                            let _ = tx2.send(Event::Message(e));
                            ctx2.request_repaint();
                        }
                    }
                });
            }
            Command::GenerateInvite => match roosync::pair::generate_invite() {
                Ok(invite) => send(&tx, Event::InviteCopied(invite.url())),
                Err(e) => send(&tx, Event::Message(e)),
            },
            Command::GenerateQr => match roosync::pair::generate_invite() {
                Ok(invite) => {
                    let url = invite.url();
                    send(&tx, Event::QrReady { url, invite });
                }
                Err(e) => send(&tx, Event::Message(e)),
            },
            Command::ReviewInvite(invite) => match open_review_checks(&invite) {
                Ok(warning) => send(&tx, Event::ReviewReady { invite, warning }),
                Err(e) => send(&tx, Event::Message(e)),
            },
            Command::ResolvePeer(name) => {
                let tx2 = tx.clone();
                let ctx2 = ctx.clone();
                std::thread::spawn(move || {
                    let outcome = (|| -> Result<roosync::invite::Invite, String> {
                        let client = roosync::syncconfig::open_cached_syncthing()?;
                        let status = roosync::tailscale::tailscale_state().map_err(|e| e.to_string())?;
                        let peer = status
                            .peers
                            .values()
                            .find(|p| {
                                let n = if p.host_name.is_empty() {
                                    p.dns_name.trim_end_matches('.').to_string()
                                } else {
                                    p.host_name.clone()
                                };
                                n == name
                            })
                            .ok_or_else(|| format!("{} is not on the tailnet anymore", name))?;
                        let ips: Vec<std::net::IpAddr> = peer.tailscale_ips.iter().filter_map(|s| s.parse().ok()).collect();
                        roosync::pair::resolve_tailnet_identity(&client, &ips, 22000, true)
                    })();
                    let event = match outcome {
                        Ok(invite) => match open_review_checks(&invite) {
                            Ok(warning) => Event::ReviewReady { invite, warning },
                            Err(e) => Event::Message(e),
                        },
                        Err(e) => Event::Message(e),
                    };
                    let _ = tx2.send(event);
                    ctx2.request_repaint();
                });
            }
            Command::Connect(invite) => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    roosync::pair::apply_invite(&client, &invite, false, false)
                })();
                match outcome {
                    Ok(()) => {
                        let display = invite.fingerprint();
                        match load_folder_rows_payload(&invite.id) {
                            Ok(rows) => {
                                send(&tx, Event::FolderRows { canonical: invite.id.clone(), display, rows });
                            }
                            Err(e) => send(&tx, Event::Message(e)),
                        }
                        emit_state(&mut caches, &tx, &ctx, &self_tx, false, false);
                    }
                    Err(e) => send(&tx, Event::Message(e)),
                }
            }
            Command::LoadFolderRows { canonical, display } => match load_folder_rows_payload(&canonical) {
                Ok(rows) => send(&tx, Event::FolderRows { canonical, display, rows }),
                Err(e) => send(&tx, Event::Message(e)),
            },
            Command::ShareFolders { canonical, display, chosen } => {
                let outcome = (|| -> Result<Vec<String>, String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    let rows: Vec<roosync::pair::FolderRow> = chosen.iter().map(|(r, _)| r.clone()).collect();
                    let passwords: HashMap<String, String> = chosen.iter().map(|(r, p)| (r.key.clone(), p.clone())).collect();
                    roosync::pair::share_chosen_folders(&client, &canonical, &display, &rows, &passwords)
                })();
                match outcome {
                    Ok(shared) => {
                        send(&tx, Event::Message(format!("Shared {} folder(s) with {}.", shared.len(), display)));
                        emit_state(&mut caches, &tx, &ctx, &self_tx, false, false);
                    }
                    Err(e) => {
                        send(&tx, Event::Message(e));
                        match load_folder_rows_payload(&canonical) {
                            Ok(rows) => send(&tx, Event::FolderRows { canonical, display, rows }),
                            Err(e2) => send(&tx, Event::Message(e2)),
                        }
                    }
                }
            }
            Command::Rename { canonical, name } => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    let body = serde_json::json!({ "name": name });
                    client.do_request("PATCH", &roosync::pair::device_config_path(&canonical), Some(body.to_string().as_bytes()))?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::SetMyName(name) => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    let my_id = match roosync::pair::fetch_snapshot(&client) {
                        Ok(snap) => snap.my_id,
                        Err(e) => return Err(e.to_string()),
                    };
                    let body = serde_json::json!({ "name": name });
                    client.do_request("PATCH", &roosync::pair::device_config_path(&my_id), Some(body.to_string().as_bytes()))?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::SetSpeed { upload, kbps } => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    let key = if upload { "maxSendKbps" } else { "maxRecvKbps" };
                    let body = serde_json::json!({ key: kbps });
                    client.do_request("PATCH", "/rest/config/options", Some(body.to_string().as_bytes()))?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::ToggleSchedule(enabled) => {
                let result = roosync::mutate_and_apply(|s| s.schedule_enabled = enabled);
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, result.err());
            }
            Command::SaveHours { start, end } => {
                let result = roosync::mutate_and_apply(|s| {
                    s.window_start_minutes = start;
                    s.window_end_minutes = end;
                    s.schedule_enabled = true;
                });
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, result.err());
            }
            Command::TogglePower(on) => {
                let result = roosync::mutate_and_apply(|s| s.wait_for_power = on);
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, result.err());
            }
            Command::ToggleLan(on) => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    roosync::policy::apply_lan_restriction(&client, on)
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::ToggleLocalAnnounce(on) => {
                let outcome = patch_options(&serde_json::json!({ "localAnnounceEnabled": on }));
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::ToggleRelays(on) => {
                let outcome = roosync::policy::with_lan_lock(|| {
                    if on && roosync::settings::load_settings()?.lan_only {
                        return Err("relays stay off while Only sync on this network is on".into());
                    }
                    patch_options(&serde_json::json!({ "relaysEnabled": on }))
                });
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::ToggleRegister(on) => {
                let result = if on {
                    roosync::register::register_agent()
                } else {
                    roosync::register::unregister_agent()
                };
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, result.err());
            }
            Command::RegisterLinks => {
                let outcome = roosync::register::register_url_handler()
                    .map(|_| "RooSync is registered to open invite links.".to_owned())
                    .unwrap_or_else(|e| e);
                send(&tx, Event::Message(outcome));
            }
            Command::OpenAdvanced => {
                if let Ok(config) = roosync::syncconfig::load_local_gui_config() {
                    let scheme = if config.tls { "https" } else { "http" };
                    let hostport = config.address.trim_start_matches("unix://");
                    let _ = roosync::tailscale::open_url(&format!("{}://{}", scheme, hostport));
                }
            }
            Command::PickFolder => {
                let tx2 = tx.clone();
                let ctx2 = ctx.clone();
                std::thread::spawn(move || {
                    let path = pick_folder_dialog().unwrap_or_default();
                    let _ = tx2.send(Event::PickedFolder(path));
                    ctx2.request_repaint();
                });
            }
            Command::SyncAll => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    roosync::transfers::report_current_network(&client, true);
                    client.do_request("POST", "/rest/roosync/v1/scan", None)?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::PauseFolder { id, paused } => {
                let outcome = (|| -> Result<(), String> {
                    if !paused {
                        let settings = roosync::settings::load_settings()?;
                        if roosync::settings::is_policy_restricted(&settings) {
                            return Err(roosync::settings::policy_pause_reason(&settings));
                        }
                    }
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    let body = serde_json::json!({ "folder": id, "paused": paused });
                    client.do_request("POST", "/rest/roosync/v1/pause", Some(body.to_string().as_bytes()))?;
                    if !paused {
                        roosync::settings::mutate_settings(|s| s.policy_paused_folders.retain(|f| f != &id))?;
                    }
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::RescanFolder(id) => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    client.do_request("POST", &format!("/rest/roosync/v1/scan?folder={}", roosync::status::url_escape(&id)), None)?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::OpenFolder(path) => {
                if let Err(e) = open_in_file_manager(&path) {
                    send(&tx, Event::Message(e));
                }
            }
            Command::LoadIgnores { id, label } => {
                let tx2 = tx.clone();
                let ctx2 = ctx.clone();
                std::thread::spawn(move || {
                    let outcome = (|| -> Result<String, String> {
                        let client = roosync::syncconfig::open_cached_syncthing()?;
                        let data = client.do_request("GET", &format!("/rest/db/ignores?folder={}", roosync::status::url_escape(&id)), None)?;
                        let value: serde_json::Value = serde_json::from_slice(&data)
                            .map_err(|_| "the Syncthing GUI returned an unexpected ignore list".to_string())?;
                        let lines: Vec<String> = value
                            .get("ignore")
                            .and_then(|v| v.as_array())
                            .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                            .unwrap_or_default();
                        Ok(lines.join("\n"))
                    })();
                    let event = match outcome {
                        Ok(text) => Event::IgnoresLoaded { id, label, text },
                        Err(e) => Event::Message(e),
                    };
                    let _ = tx2.send(event);
                    ctx2.request_repaint();
                });
            }
            Command::SaveIgnores { id, text } => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    let lines: Vec<String> = text.lines().map(|l| l.to_string()).collect();
                    let body = serde_json::json!({ "ignore": lines });
                    client.do_request("POST", &format!("/rest/db/ignores?folder={}", roosync::status::url_escape(&id)), Some(body.to_string().as_bytes()))?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::LoadLogs => {
                let tx2 = tx.clone();
                let ctx2 = ctx.clone();
                std::thread::spawn(move || {
                    let outcome = (|| -> Result<Vec<String>, String> {
                        let client = roosync::syncconfig::open_cached_syncthing()?;
                        let data = client.do_request("GET", "/rest/system/log", None)?;
                        let value: serde_json::Value = serde_json::from_slice(&data)
                            .map_err(|_| "the Syncthing GUI returned an unexpected log".to_string())?;
                        let lines = value
                            .get("messages")
                            .and_then(|v| v.as_array())
                            .map(|a| {
                                a.iter()
                                    .filter_map(|m| {
                                        let when = m.get("when").and_then(|x| x.as_str()).unwrap_or("");
                                        let message = m.get("message").and_then(|x| x.as_str()).unwrap_or("");
                                        if message.is_empty() {
                                            None
                                        } else {
                                            Some(format!("{} {}", when, message))
                                        }
                                    })
                                    .collect()
                            })
                            .unwrap_or_default();
                        Ok(lines)
                    })();
                    let event = match outcome {
                        Ok(lines) => Event::LogsLoaded(lines),
                        Err(e) => Event::Message(e),
                    };
                    let _ = tx2.send(event);
                    ctx2.request_repaint();
                });
            }
            Command::LoadConflicts { id, label, path } => {
                let tx2 = tx.clone();
                let ctx2 = ctx.clone();
                std::thread::spawn(move || {
                    let files = roosync::status::scan_conflicts(&path)
                        .into_iter()
                        .filter_map(|file| roosync::status::review_conflict(&path, &file.path).ok())
                        .collect();
                    let _ = tx2.send(Event::ConflictsLoaded { folder_id: id, label, files });
                    ctx2.request_repaint();
                });
            }
            Command::ResolveConflict { folder_id, folder_path, conflict, choice } => {
                let outcome = roosync::status::resolve_conflict(&folder_path, &conflict, choice);
                if let Err(e) = outcome {
                    send(&tx, Event::Message(e));
                } else {
                    send(&tx, Event::ConflictResolved { folder_id: folder_id.clone(), path: conflict.path.clone() });
                    if let Ok(client) = roosync::syncconfig::open_cached_syncthing() {
                        let _ = client.do_request("POST", &format!("/rest/roosync/v1/scan?folder={}", roosync::status::url_escape(&folder_id)), None);
                    }
                }
                caches.scan_seqs.insert(folder_id, -1);
                emit_state(&mut caches, &tx, &ctx, &self_tx, false, false);
            }
            Command::SetOrder { id, order } => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    let body = serde_json::json!({ "order": order });
                    client.do_request("PATCH", &format!("/rest/roosync/v1/folder?folder={}", roosync::status::url_escape(&id)), Some(body.to_string().as_bytes()))?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::SetSaver { id, enabled } => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    let body = serde_json::json!({ "rooDataSaver": enabled });
                    client.do_request("PATCH", &format!("/rest/roosync/v1/folder?folder={}", roosync::status::url_escape(&id)), Some(body.to_string().as_bytes()))?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::Prioritize { id, file } => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    client.do_request("POST", &format!("/rest/db/prio?folder={}&file={}", roosync::status::url_escape(&id), roosync::status::url_escape(&file)), None)?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::SetConnectionMetered(value) => {
                let result = roosync::settings::mutate_settings(|settings| settings.connection_metered = value);
                if result.is_ok() {
                    if let Ok(client) = roosync::syncconfig::open_cached_syncthing() {
                        roosync::transfers::report_current_network(&client, true);
                    }
                }
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, result.err().map(|e| e.to_string()));
            }
            Command::PickFileForFolder { id } => {
                let tx2 = tx.clone();
                let ctx2 = ctx.clone();
                let self2 = self_tx.clone();
                std::thread::spawn(move || {
                    let outcome = pick_file_dialog()
                        .ok_or_else(|| "No file was chosen.".to_string())
                        .and_then(|file| {
                            let client = roosync::syncconfig::open_cached_syncthing()?;
                            let snapshot = roosync::pair::fetch_snapshot(&client).map_err(|e| e.to_string())?;
                            let folder = snapshot.folders.iter().find(|folder| folder.id == id).ok_or_else(|| "The folder is no longer configured.".to_string())?;
                            if folder.paused || !matches!(folder.folder_type.as_str(), "sendreceive" | "sendonly") {
                                return Err("This folder cannot receive files right now.".to_string());
                            }
                            let target = if folder.resolved_path.is_empty() { folder.path.clone() } else { folder.resolved_path.clone() };
                            add_file_to_folder(&target, std::path::Path::new(&file))
                        });
                    if let Err(error) = outcome {
                        if error != "No file was chosen." {
                            let _ = tx2.send(Event::Message(error));
                            ctx2.request_repaint();
                        }
                    } else if let Ok(client) = roosync::syncconfig::open_cached_syncthing() {
                        let _ = client.do_request("POST", &format!("/rest/roosync/v1/scan?folder={}", roosync::status::url_escape(&id)), None);
                        let _ = self2.send(Command::QuickRefresh);
                    }
                });
            }
            Command::AcceptDevice { id, name } => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    let body = serde_json::json!({
                        "deviceID": id,
                        "name": name,
                        "addresses": ["dynamic"],
                        "introducer": false,
                        "autoAcceptFolders": false,
                    });
                    client.do_request("POST", "/rest/config/devices", Some(body.to_string().as_bytes()))?;
                    let _ = roosync::policy::restrict_new_devices(&client);
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::DismissDevice(id) => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    client.do_request("DELETE", &format!("/rest/cluster/pending/devices?device={}", roosync::status::url_escape(&id)), None)?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::AcceptFolder { id, label, offered_by, expected_path } => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    let snapshot = roosync::pair::fetch_snapshot(&client).map_err(|e| e.to_string())?;
                    if snapshot.require_offer(&id, &offered_by)?.label != label {
                        return Err("This folder offer changed. Review the pending shares again.".into());
                    }
                    let my_id = &snapshot.my_id;
                    let canonical = roosync::pair::canonical_of(&offered_by);
                    if canonical.is_empty() { return Err("The offering device ID is invalid.".into()); }
                    let untrusted = snapshot.devices.iter()
                        .find(|device| device.device_id == offered_by && device.device_id != *my_id)
                        .ok_or("The offering device is not paired.")?
                        .untrusted;
                    if let Some(path) = expected_path {
                        let body = serde_json::json!({
                            "deviceID": canonical,
                            "folderID": id,
                            "expectedPath": path,
                            "expectedUntrusted": untrusted,
                        });
                        client.do_request("POST", "/rest/roosync/v1/share", Some(body.to_string().as_bytes()))?;
                        return Ok(());
                    }
                    let body = serde_json::json!({"folderID": id, "deviceID": canonical, "label": label});
                    client.do_request("POST", "/rest/roosync/v1/accept-new", Some(body.to_string().as_bytes()))?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
            Command::DismissFolder { id, device } => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_cached_syncthing()?;
                    roosync::pair::fetch_snapshot(&client).map_err(|e| e.to_string())?.require_offer(&id, &device)?;
                    client.do_request("DELETE", &format!("/rest/cluster/pending/folders?folder={}&device={}", roosync::status::url_escape(&id), roosync::status::url_escape(&device)), None)?;
                    Ok(())
                })();
                emit_action_state(&mut caches, &tx, &ctx, &self_tx, outcome.err());
            }
        }
    }
}


fn pick_file_dialog() -> Option<String> {
    rfd::FileDialog::new()
        .set_title("Choose a file to add")
        .pick_file()
        .map(|p| p.to_string_lossy().to_string())
}

fn add_file_to_folder(folder_path: &str, source: &std::path::Path) -> Result<(), String> {
    let root = std::path::Path::new(folder_path);
    let root_meta = std::fs::symlink_metadata(root).map_err(|e| format!("could not inspect the folder: {}", e))?;
    if root_meta.file_type().is_symlink() || !root_meta.file_type().is_dir() {
        return Err("the sync folder is not a real directory".into());
    }
    let source_meta = std::fs::symlink_metadata(source).map_err(|e| format!("could not inspect the file: {}", e))?;
    if source_meta.file_type().is_symlink() || !source_meta.file_type().is_file() {
        return Err("only a plain regular file can be added".into());
    }
    let name = source.file_name().and_then(|n| n.to_str()).ok_or("the file name is invalid")?;
    let lower = name.to_ascii_lowercase();
    if name.is_empty() || name == "." || name == ".." || name.contains(['/', '\\']) || lower == ".stfolder" || lower == ".stignore" || lower == ".stversions" || name.starts_with(".syncthing.") || name.starts_with("~syncthing~") || name.contains(".sync-conflict-") || name.chars().any(char::is_control) {
        return Err("that file name cannot be added to a sync folder".into());
    }
    let destination = root.join(name);
    if destination.exists() {
        return Err("a file with that name already exists in the folder".into());
    }
    let temporary = root.join(format!(".syncthing.{}.tmp", uuid_like()));
    {
        let mut input = std::fs::File::open(source).map_err(|e| format!("could not open the file: {}", e))?;
        let mut output = std::fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&temporary)
            .map_err(|e| format!("could not stage the file: {}", e))?;
        let copy_result = (|| -> Result<(), String> {
            std::io::copy(&mut input, &mut output).map_err(|e| format!("could not copy the file: {}", e))?;
            output.sync_all().map_err(|e| format!("could not finish staging the file: {}", e))
        })();
        if let Err(error) = copy_result {
            drop(output);
            let _ = std::fs::remove_file(&temporary);
            return Err(error);
        }
    }
    match std::fs::hard_link(&temporary, &destination) {
        Ok(()) => {
            let _ = std::fs::remove_file(&temporary);
            Ok(())
        }
        Err(e) => {
            let _ = std::fs::remove_file(&temporary);
            if destination.exists() {
                Err("a file with that name already exists in the folder".into())
            } else {
                Err(format!("could not add the file: {}", e))
            }
        }
    }
}

fn uuid_like() -> String {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos();
    format!("{:x}-{:x}", now, std::process::id())
}

fn patch_options(body: &serde_json::Value) -> Result<(), String> {
    let client = roosync::syncconfig::open_cached_syncthing()?;
    client.do_request("PATCH", "/rest/config/options", Some(body.to_string().as_bytes()))?;
    Ok(())
}

enum Modal {
    None,
    Review { invite: roosync::invite::Invite, warning: String },
    ChooseFolders { canonical: String, display: String },
    Rename { canonical: String, original: String },
    RenameSelf { original: String },
    Hours { start: String, end: String },
    Speed { upload: bool, custom: String },
    Browse { canonical: String, display: String },
    Ignores { id: String, label: String, text: String, preview: Vec<String> },
    Logs,
    Conflicts { folder_id: String, label: String },
    Transfers { folder_id: String, label: String },
    Qr { url: String, invite: roosync::invite::Invite, advanced: bool },
    FirstRunShare { path: String },
}

struct ShareRow {
    row: roosync::pair::FolderRow,
    needs_password: bool,
    checked: bool,
    password: String,
}

#[derive(PartialEq, Clone, Copy)]
enum Screen {
    Devices,
    Folders,
    Activity,
    Settings,
}

struct RoosyncApp {
    tx: mpsc::Sender<Command>,
    rx: mpsc::Receiver<Event>,
    state: UiState,
    have_state: bool,
    waiting_since: Option<std::time::Instant>,
    last_refresh_sent: std::time::Instant,
    screen: Screen,
    modal: Modal,
    paste_buffer: String,
    rename_buffer: String,
    browse_buffer: String,
    share_rows: Vec<ShareRow>,
    conflict_files: HashMap<String, Vec<roosync::status::ConflictFile>>,
    log_lines: Vec<String>,
    log_filter: String,
    copied_at: Option<std::time::Instant>,
    copied_id_at: Option<std::time::Instant>,
    pending_copy: Option<String>,
    pending_first_share_path: Option<String>,
    first_run_pick: bool,
    focus_paste_invite: bool,
    notice: Option<(String, std::time::Instant)>,
    last_dark: Option<bool>,
    qr_texture: Option<(String, egui::TextureHandle)>,
    active_transfers_folder: Option<String>,
    onboarding_since: Option<std::time::Instant>,
}

impl RoosyncApp {
    fn new(invite: Option<String>, ctx: egui::Context) -> Self {
        let (cmd_tx, cmd_rx) = mpsc::channel::<Command>();
        let (event_tx, event_rx) = mpsc::channel::<Event>();
        let worker_self = cmd_tx.clone();
        let worker_ctx = ctx.clone();
        let firewall_tx = event_tx.clone();
        std::thread::spawn(move || worker(cmd_rx, event_tx, worker_ctx, worker_self));
        let watcher_tx = cmd_tx.clone();
        std::thread::spawn(move || watch_events(watcher_tx));
        spawn_firewall_check(firewall_tx, ctx.clone());
        let mut app = RoosyncApp {
            tx: cmd_tx,
            rx: event_rx,
            state: UiState::default(),
            have_state: false,
            waiting_since: None,
            last_refresh_sent: std::time::Instant::now(),
            screen: Screen::Devices,
            modal: Modal::None,
            paste_buffer: String::new(),
            rename_buffer: String::new(),
            browse_buffer: String::new(),
            share_rows: Vec::new(),
            conflict_files: HashMap::new(),
            log_lines: Vec::new(),
            log_filter: String::new(),
            copied_at: None,
            copied_id_at: None,
            pending_copy: None,
            pending_first_share_path: None,
            first_run_pick: false,
            focus_paste_invite: false,
            notice: None,
            last_dark: None,
            qr_texture: None,
            active_transfers_folder: None,
            onboarding_since: None,
        };
        app.send(Command::Refresh);
        if let Some(raw) = invite {
            if let Ok(parsed) = roosync::invite::parse_invite(&raw) {
                app.send(Command::ReviewInvite(parsed));
            }
        }
        app
    }

    fn status_text(&self) -> &str {
        if let Some((message, at)) = &self.notice {
            if at.elapsed() < std::time::Duration::from_secs(20) {
                return message;
            }
        }
        &self.state.status_line
    }

    fn send(&mut self, command: Command) {
        if self.tx.send(command).is_ok() {
            self.waiting_since = Some(std::time::Instant::now());
        }
    }

    fn drain_events(&mut self) {
        while let Ok(event) = self.rx.try_recv() {
            match event {
                Event::State(state, quick) => {
                    self.state = *state;
                    self.have_state = true;
                    if !quick {
                        self.waiting_since = None;
                    }
                }
                Event::ReviewReady { invite, warning } => {
                    self.modal = Modal::Review { invite, warning };
                    self.waiting_since = None;
                }
                Event::InviteCopied(url) => {
                    self.pending_copy = Some(url);
                    self.copied_at = Some(std::time::Instant::now());
                    self.waiting_since = None;
                }
                Event::FolderRows { canonical, display, rows } => {
                    let first_path = self.pending_first_share_path.clone();
                    self.share_rows = rows
                        .into_iter()
                        .map(|(r, needs)| ShareRow {
                            row: r,
                            needs_password: needs,
                            checked: false,
                            password: String::new(),
                        })
                        .collect();
                    if let Some(path) = first_path {
                        self.add_share_path(&path);
                        self.pending_first_share_path = None;
                    }
                    self.modal = Modal::ChooseFolders { canonical, display };
                    self.waiting_since = None;
                }
                Event::QrReady { url, invite } => {
                    self.modal = Modal::Qr { url, invite, advanced: false };
                    self.waiting_since = None;
                }
                Event::Message(message) => {
                    self.notice = Some((message, std::time::Instant::now()));
                    self.waiting_since = None;
                }
                Event::PickedFolder(path) => {
                    if !path.is_empty() {
                        if self.first_run_pick {
                            self.first_run_pick = false;
                            self.pending_first_share_path = Some(path.clone());
                            self.modal = Modal::FirstRunShare { path };
                        } else if matches!(self.modal, Modal::ChooseFolders { .. }) {
                            self.add_share_path(&path);
                        } else {
                            self.browse_buffer = path;
                        }
                    } else {
                        self.first_run_pick = false;
                    }
                    self.waiting_since = None;
                }
                Event::FirewallStatus(exists) => {
                    self.state.firewall_blocked = !exists;
                }
                Event::ConflictCounts(map, activities) => {
                    for (id, files) in map {
                        if let Some(row) = self.state.folders.iter_mut().find(|row| row.id == id) {
                            row.conflict_count = files.len();
                        }
                    }
                    self.state.activities = activities;
                }
                Event::ConflictsLoaded { folder_id, label, files } => {
                    self.conflict_files.insert(folder_id.clone(), files);
                    self.modal = Modal::Conflicts { folder_id, label };
                    self.waiting_since = None;
                }
                Event::ConflictResolved { folder_id, path } => {
                    if let Some(files) = self.conflict_files.get_mut(&folder_id) {
                        files.retain(|file| file.path != path);
                    }
                    if let Some(row) = self.state.folders.iter_mut().find(|row| row.id == folder_id) {
                        row.conflict_count = row.conflict_count.saturating_sub(1);
                    }
                }
                Event::IgnoresLoaded { id, label, text } => {
                    self.modal = Modal::Ignores { id, label, text, preview: Vec::new() };
                    self.waiting_since = None;
                }
                Event::LogsLoaded(lines) => {
                    self.log_lines = lines;
                    self.log_filter.clear();
                    self.modal = Modal::Logs;
                    self.waiting_since = None;
                }
            }
        }
    }
}

impl eframe::App for RoosyncApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.drain_events();
        let current_transfers_folder = match &self.modal {
            Modal::Transfers { folder_id, .. } => Some(folder_id.clone()),
            _ => None,
        };
        if current_transfers_folder != self.active_transfers_folder {
            self.active_transfers_folder = current_transfers_folder.clone();
            let _ = self.tx.send(Command::SetActiveTransfersFolder(current_transfers_folder));
        }
        if let Some(text) = self.pending_copy.take() {
            ctx.copy_text(text);
        }
        let dark = ctx.style().visuals.dark_mode;
        if self.last_dark != Some(dark) {
            self.last_dark = Some(dark);
            apply_shell_style(ctx, dark);
        }
        let needs_tailscale = self.state.setup == "sign-in" || self.state.setup == "no-tailscale";
        let refresh_interval = if needs_tailscale {
            let started = self.onboarding_since.get_or_insert_with(std::time::Instant::now);
            if started.elapsed() < std::time::Duration::from_secs(120) {
                std::time::Duration::from_secs(3)
            } else {
                std::time::Duration::from_secs(15)
            }
        } else {
            self.onboarding_since = None;
            std::time::Duration::from_secs(15)
        };
        if self.waiting_since.is_none() && self.last_refresh_sent.elapsed() > refresh_interval {
            self.last_refresh_sent = std::time::Instant::now();
            self.send(Command::Refresh);
        }
        if self.copied_at.map(|t| t.elapsed() < std::time::Duration::from_secs(3)).unwrap_or(false)
            || self.copied_id_at.map(|t| t.elapsed() < std::time::Duration::from_secs(3)).unwrap_or(false)
        {
            ctx.request_repaint_after(std::time::Duration::from_millis(300));
        } else if let Some(since) = self.waiting_since {
            if since.elapsed() < std::time::Duration::from_secs(2) {
                ctx.request_repaint_after(std::time::Duration::from_secs(2).saturating_sub(since.elapsed()) + std::time::Duration::from_millis(50));
            }
        } else {
            ctx.request_repaint_after(
                refresh_interval
                    .saturating_sub(self.last_refresh_sent.elapsed())
                    .max(std::time::Duration::from_millis(250)),
            );
        }
        if let Some((_, at)) = &self.notice {
            if let Some(remaining) = std::time::Duration::from_secs(20).checked_sub(at.elapsed()) {
                ctx.request_repaint_after(remaining + std::time::Duration::from_millis(50));
            }
        }

        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(window_bg(dark)).inner_margin(egui::Margin::same(0)))
            .show(ctx, |ui| {
                egui::ScrollArea::vertical().show(ui, |ui| {
                    ui.add_space(20.0);
                    centered_column(ui, |ui| {
                        ui.horizontal(|ui| {
                            ui.label(egui::RichText::new("RooSync").size(20.0).family(semibold_family()).strong());
                            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                self.segmented_control(ui);
                            });
                        });
                        ui.add_space(20.0);
                        let waiting = self
                            .waiting_since
                            .map(|since| since.elapsed() > std::time::Duration::from_secs(2))
                            .unwrap_or(false);
                        if waiting {
                            ui.label(egui::RichText::new("Waiting for the sync engine").size(12.5).color(caption_color(dark)));
                            ui.add_space(8.0);
                        }
                        match self.screen {
                            Screen::Devices => self.devices_screen(ui),
                            Screen::Folders => self.folders_screen(ui),
                            Screen::Activity => self.activity_screen(ui),
                            Screen::Settings => self.settings_screen(ui),
                        }
                        ui.add_space(20.0);
                    });
                });
            });
        self.show_modals(ctx);
    }
}

fn semibold_family() -> egui::FontFamily {
    egui::FontFamily::Name("semibold".into())
}

fn accent(dark: bool) -> egui::Color32 {
    if dark {
        egui::Color32::from_rgb(0x5E, 0x5C, 0xE6)
    } else {
        egui::Color32::from_rgb(0x58, 0x56, 0xD6)
    }
}

fn window_bg(dark: bool) -> egui::Color32 {
    if dark {
        egui::Color32::from_rgb(0x1C, 0x1C, 0x1E)
    } else {
        egui::Color32::from_rgb(0xF2, 0xF2, 0xF5)
    }
}

fn card_fill(dark: bool) -> egui::Color32 {
    if dark {
        egui::Color32::from_rgb(0x2C, 0x2C, 0x2E)
    } else {
        egui::Color32::WHITE
    }
}

fn card_border(dark: bool) -> egui::Color32 {
    if dark {
        egui::Color32::from_white_alpha(26)
    } else {
        egui::Color32::from_black_alpha(24)
    }
}

fn hairline(dark: bool) -> egui::Color32 {
    if dark {
        egui::Color32::from_white_alpha(20)
    } else {
        egui::Color32::from_black_alpha(18)
    }
}

fn caption_color(dark: bool) -> egui::Color32 {
    if dark {
        egui::Color32::from_rgb(0xA9, 0xA9, 0xAE)
    } else {
        egui::Color32::from_rgb(0x5F, 0x5F, 0x66)
    }
}

fn destructive_color(dark: bool) -> egui::Color32 {
    if dark {
        egui::Color32::from_rgb(0xFF, 0x69, 0x58)
    } else {
        egui::Color32::from_rgb(0xD7, 0x00, 0x15)
    }
}

fn dot_green(dark: bool) -> egui::Color32 {
    if dark {
        egui::Color32::from_rgb(0x30, 0xD1, 0x58)
    } else {
        egui::Color32::from_rgb(0x28, 0xA0, 0x46)
    }
}

fn dot_grey() -> egui::Color32 {
    egui::Color32::from_rgb(0x8E, 0x8E, 0x93)
}

fn apply_shell_style(ctx: &egui::Context, dark: bool) {
    let mut style = (*ctx.style()).clone();
    style.spacing.item_spacing = egui::vec2(8.0, 4.0);
    style.spacing.button_padding = egui::vec2(12.0, 6.0);
    style.spacing.window_margin = egui::Margin::same(16);
    let ac = accent(dark);
    style.visuals.selection.bg_fill = ac;
    style.visuals.hyperlink_color = ac;
    style.visuals.widgets.inactive.corner_radius = egui::CornerRadius::same(6);
    style.visuals.widgets.hovered.corner_radius = egui::CornerRadius::same(6);
    style.visuals.widgets.active.corner_radius = egui::CornerRadius::same(6);
    let primary_text = if dark {
        egui::Color32::from_rgb(0xF2, 0xF2, 0xF7)
    } else {
        egui::Color32::from_rgb(0x1D, 0x1D, 0x1F)
    };
    style.visuals.override_text_color = Some(primary_text);
    ctx.set_style(style);
}

fn centered_column(ui: &mut egui::Ui, add: impl FnOnce(&mut egui::Ui)) {
    let avail = ui.available_width();
    let content_w = avail.min(720.0);
    let pad = ((avail - content_w) / 2.0).max(0.0);
    ui.horizontal(|ui| {
        ui.add_space(pad);
        ui.allocate_ui_with_layout(
            egui::vec2(content_w, ui.available_height()),
            egui::Layout::top_down(egui::Align::Min),
            |ui| {
                ui.set_max_width(content_w);
                add(ui);
            },
        );
    });
}

fn section_header(ui: &mut egui::Ui, text: &str) {
    let dark = ui.visuals().dark_mode;
    ui.label(egui::RichText::new(text).size(13.0).family(semibold_family()).color(caption_color(dark)));
    ui.add_space(4.0);
}

fn card(ui: &mut egui::Ui, add: impl FnOnce(&mut egui::Ui)) {
    let dark = ui.visuals().dark_mode;
    egui::Frame::new()
        .fill(card_fill(dark))
        .stroke(egui::Stroke::new(1.0_f32, card_border(dark)))
        .corner_radius(egui::CornerRadius::same(8))
        .inner_margin(egui::Margin::symmetric(16, 4))
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            add(ui);
        });
}

fn card_separator(ui: &mut egui::Ui) {
    let dark = ui.visuals().dark_mode;
    let rect = ui.available_rect_before_wrap();
    let y = rect.top() + 2.0;
    ui.painter().hline(rect.left() - 8.0..=rect.right() + 8.0, y, egui::Stroke::new(1.0_f32, hairline(dark)));
    ui.add_space(4.0);
}

fn status_dot(ui: &mut egui::Ui, color: egui::Color32) {
    let (rect, _) = ui.allocate_exact_size(egui::vec2(10.0, 10.0), egui::Sense::hover());
    ui.painter().circle_filled(rect.center(), 4.0, color);
}

fn primary_button(ui: &mut egui::Ui, text: &str) -> egui::Response {
    let dark = ui.visuals().dark_mode;
    ui.add(egui::Button::new(egui::RichText::new(text).size(14.0).color(egui::Color32::WHITE)).fill(accent(dark)))
}

fn primary_button_enabled(ui: &mut egui::Ui, text: &str, enabled: bool) -> egui::Response {
    let dark = ui.visuals().dark_mode;
    ui.add_enabled(enabled, egui::Button::new(egui::RichText::new(text).size(14.0).color(egui::Color32::WHITE)).fill(accent(dark)))
}

fn secondary_button(ui: &mut egui::Ui, text: &str) -> egui::Response {
    ui.add(egui::Button::new(egui::RichText::new(text).size(14.0)))
}

fn square_checkbox(ui: &mut egui::Ui, checked: &mut bool, label: &str) -> egui::Response {
    let desired = egui::vec2(18.0, 18.0);
    let (rect, mut response) = ui.allocate_exact_size(desired, egui::Sense::click());
    if response.clicked() {
        *checked = !*checked;
        response.mark_changed();
    }
    let label_owned = label.to_string();
    let is_checked = *checked;
    response.widget_info(move || egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, is_checked, label_owned.clone()));
    if ui.is_rect_visible(rect) {
        let dark = ui.visuals().dark_mode;
        let border = if dark {
            egui::Color32::from_rgb(0x98, 0x98, 0x9D)
        } else {
            egui::Color32::from_rgb(0x8E, 0x8E, 0x93)
        };
        let radius = egui::CornerRadius::same(4);
        if *checked {
            ui.painter().rect_filled(rect, radius, accent(dark));
            let (l, r, t, b) = (rect.left(), rect.right(), rect.top(), rect.bottom());
            let points = vec![
                egui::pos2(l + 4.0, rect.center().y + 0.5),
                egui::pos2(l + 7.5, b - 4.5),
                egui::pos2(r - 4.0, t + 4.5),
            ];
            ui.painter().add(egui::Shape::line(points, egui::Stroke::new(1.8_f32, egui::Color32::WHITE)));
        } else {
            ui.painter().rect_stroke(rect, radius, egui::Stroke::new(1.5_f32, border), egui::StrokeKind::Inside);
        }
    }
    if response.hovered() {
        ui.ctx().set_cursor_icon(egui::CursorIcon::PointingHand);
    }
    response
}

fn switch_widget(ui: &mut egui::Ui, on: bool, label: &str) -> egui::Response {
    let desired = egui::vec2(46.0, 28.0);
    let (rect, response) = ui.allocate_exact_size(desired, egui::Sense::click());
    let label_owned = label.to_string();
    response.widget_info(move || egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, on, label_owned.clone()));
    if ui.is_rect_visible(rect) {
        let dark = ui.visuals().dark_mode;
        let how_on = ui.ctx().animate_bool(response.id, on);
        let pill_rect = rect.shrink2(egui::vec2(0.0, 2.0));
        let track_off = if dark {
            egui::Color32::from_rgb(0x57, 0x57, 0x5C)
        } else {
            egui::Color32::from_rgb(0xC7, 0xC7, 0xCC)
        };
        let track = track_off.lerp_to_gamma(accent(dark), how_on);
        ui.painter().rect_filled(pill_rect, pill_rect.height() / 2.0, track);
        let knob_r = pill_rect.height() / 2.0 - 2.0;
        let travel = (pill_rect.width() - 4.0 - 2.0 * knob_r).max(0.0);
        let x = pill_rect.left() + 2.0 + knob_r + travel * how_on;
        ui.painter().circle_filled(egui::pos2(x, pill_rect.center().y), knob_r, egui::Color32::WHITE);
    }
    if response.hovered() {
        ui.ctx().set_cursor_icon(egui::CursorIcon::PointingHand);
    }
    response
}

fn dots_button(ui: &mut egui::Ui, id: egui::Id, label: &str) -> egui::Response {
    let desired = egui::vec2(28.0, 24.0);
    let (_, rect) = ui.allocate_space(desired);
    let response = ui.interact(rect, id, egui::Sense::click());
    let label_owned = label.to_string();
    response.widget_info(move || egui::WidgetInfo::labeled(egui::WidgetType::Button, true, label_owned.clone()));
    if ui.is_rect_visible(rect) {
        let dark = ui.visuals().dark_mode;
        let dot = if response.hovered() {
            ui.visuals().text_color()
        } else {
            caption_color(dark)
        };
        if response.hovered() {
            ui.painter().rect_filled(rect, 6.0, ui.visuals().widgets.hovered.bg_fill);
        }
        let cy = rect.center().y;
        for i in 0..3 {
            let cx = rect.center().x - 6.0 + (i as f32) * 6.0;
            ui.painter().circle_filled(egui::pos2(cx, cy), 1.6, dot);
        }
    }
    if response.hovered() {
        ui.ctx().set_cursor_icon(egui::CursorIcon::PointingHand);
    }
    response
}

impl RoosyncApp {
    fn segmented_control(&mut self, ui: &mut egui::Ui) {
        let dark = ui.visuals().dark_mode;
        let backdrop = if dark {
            egui::Color32::from_black_alpha(60)
        } else {
            egui::Color32::from_black_alpha(14)
        };
        egui::Frame::new()
            .fill(backdrop)
            .corner_radius(egui::CornerRadius::same(8))
            .inner_margin(egui::Margin::same(2))
            .show(ui, |ui| {
                ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| {
                    ui.spacing_mut().item_spacing.x = 0.0;
                    for (screen, label) in [(Screen::Devices, "Devices"), (Screen::Folders, "Folders"), (Screen::Activity, "Activity"), (Screen::Settings, "Settings")] {
                        let selected = self.screen == screen;
                        let text = egui::RichText::new(label).size(14.0).color(if selected {
                            egui::Color32::WHITE
                        } else {
                            ui.visuals().text_color()
                        });
                        let button = egui::Button::new(text).min_size(egui::vec2(96.0, 28.0));
                        let button = if selected {
                            button.fill(accent(dark))
                        } else {
                            button.frame(false)
                        };
                        let response = ui.add(button);
                        access_label(ui.ctx(), response.id, label);
                        if response.clicked() {
                            self.screen = screen;
                        }
                    }
                });
            });
    }

    fn devices_screen(&mut self, ui: &mut egui::Ui) {
        let dark = ui.visuals().dark_mode;
        let mut actions: Vec<Command> = Vec::new();
        let setup = self.state.setup.clone();
        if !setup.is_empty() && setup != "ready" {
            card(ui, |ui| {
                ui.add_space(8.0);
                let (text, button) = match setup.as_str() {
                    "down" => ("Sync is not running on this computer.", "Start sync"),
                    "stock" => ("This profile runs a stock syncthing without the RooSync extension. Switching shuts it down through its own API and starts the RooSync engine on the same profile. Your configuration, devices and folders stay exactly as they are.", "Switch this profile to RooSync"),
                    "no-tailscale" => ("Tailscale is not installed. RooSync pairs devices over your tailnet.", "Install Tailscale"),
                    "sign-in" => ("Tailscale is installed but not connected.", "Sign in to Tailscale"),
                    _ => ("", ""),
                };
                if setup == "sign-in" && !self.state.setup_detail.is_empty() {
                    ui.label(egui::RichText::new(format!("{} ({})", text, self.state.setup_detail)).size(14.0));
                } else if !text.is_empty() {
                    ui.label(egui::RichText::new(text).size(14.0));
                }
                ui.add_space(8.0);
                if !button.is_empty() {
                    let response = primary_button(ui, button);
                    access_label(ui.ctx(), response.id, button);
                    if response.clicked() {
                        actions.push(match setup.as_str() {
                            "down" => Command::StartSync,
                            "stock" => Command::SwitchProfile,
                            "no-tailscale" => Command::InstallTailscale,
                            _ => Command::SignInTailscale,
                        });
                    }
                }
                ui.add_space(8.0);
            });
            ui.add_space(16.0);
        }
        if setup == "ready" && self.state.firewall_blocked {
            card(ui, |ui| {
                ui.add_space(8.0);
                ui.label(egui::RichText::new("Allow RooSync through Windows Firewall so your other devices can reach this PC.").size(14.0));
                ui.add_space(8.0);
                let response = primary_button(ui, "Allow");
                access_label(ui.ctx(), response.id, "Allow RooSync through Windows Firewall");
                if response.clicked() {
                    actions.push(Command::AllowFirewall);
                }
                ui.add_space(8.0);
            });
            ui.add_space(16.0);
        }
        let status_text = self.status_text().to_string();
        if !status_text.is_empty() {
            ui.label(egui::RichText::new(status_text).size(12.5).color(caption_color(dark)));
            ui.add_space(8.0);
        }
        if self.state.upload_bps > 1.0 || self.state.download_bps > 1.0 {
            ui.label(
                egui::RichText::new(format!(
                    "Transferring: \u{2191} {} \u{2193} {}",
                    roosync::status::format_rate(self.state.upload_bps),
                    roosync::status::format_rate(self.state.download_bps)
                ))
                .size(12.5)
                .color(caption_color(dark)),
            );
            ui.add_space(8.0);
        }
        let first_run = setup == "ready"
            && self.state.rows.is_empty()
            && self.state.folders.is_empty()
            && self.state.pending_devices.is_empty()
            && self.state.pending_folders.is_empty();
        if setup == "ready" && (!self.state.pending_devices.is_empty() || !self.state.pending_folders.is_empty()) {
            section_header(ui, "Pending shares");
            let pending_devices = self.state.pending_devices.clone();
            let pending_folders = self.state.pending_folders.clone();
            let total = pending_devices.len() + pending_folders.len();
            card(ui, |ui| {
                let mut index = 0usize;
                for (id, name) in &pending_devices {
                    ui.add_space(4.0);
                    ui.horizontal(|ui| {
                        ui.set_min_height(36.0);
                        ui.vertical(|ui| {
                            let title = if name.is_empty() { id.clone() } else { name.clone() };
                            ui.label(egui::RichText::new(title).size(14.0).family(semibold_family()));
                            let short: String = id.chars().take(7).collect();
                            ui.label(egui::RichText::new(format!("{}\u{2026}", short)).size(12.5).color(caption_color(dark)));
                        });
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let accept = primary_button(ui, "Accept");
                            access_label(ui.ctx(), accept.id, &format!("Accept device {}", id));
                            if accept.clicked() {
                                actions.push(Command::AcceptDevice { id: id.clone(), name: name.clone() });
                            }
                            let dismiss = secondary_button(ui, "Dismiss");
                            access_label(ui.ctx(), dismiss.id, &format!("Dismiss device {}", id));
                            if dismiss.clicked() {
                                actions.push(Command::DismissDevice(id.clone()));
                            }
                        });
                    });
                    ui.add_space(4.0);
                    index += 1;
                    if index < total {
                        card_separator(ui);
                    }
                }
                for (fid, label, offered_by, device) in &pending_folders {
                    ui.add_space(4.0);
                    ui.horizontal(|ui| {
                        ui.set_min_height(36.0);
                        ui.vertical(|ui| {
                            let title = if label.is_empty() { fid.clone() } else { label.clone() };
                            ui.label(egui::RichText::new(title).size(14.0).family(semibold_family()));
                            ui.label(egui::RichText::new(format!("Offered by {}", offered_by)).size(12.5).color(caption_color(dark)));
                        });
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let accept = primary_button(ui, "Accept");
                            access_label(ui.ctx(), accept.id, &format!("Accept folder {}", fid));
                            if accept.clicked() {
                                let expected_path = self.state.folders.iter().find(|f| f.id == *fid).map(|f| f.path.clone());
                                actions.push(Command::AcceptFolder { id: fid.clone(), label: label.clone(), offered_by: device.clone(), expected_path });
                            }
                            let dismiss = secondary_button(ui, "Dismiss");
                            access_label(ui.ctx(), dismiss.id, &format!("Dismiss folder {}", fid));
                            if dismiss.clicked() {
                                actions.push(Command::DismissFolder { id: fid.clone(), device: device.clone() });
                            }
                        });
                    });
                    ui.add_space(4.0);
                    index += 1;
                    if index < total {
                        card_separator(ui);
                    }
                }
            });
            ui.add_space(16.0);
        }
        if first_run {
            card(ui, |ui| {
                ui.add_space(8.0);
                ui.label(egui::RichText::new("Where are your files?").size(17.0).family(semibold_family()));
                ui.add_space(4.0);
                ui.label(egui::RichText::new("Start with a folder here or connect another device first.").size(12.5).color(caption_color(dark)));
                ui.add_space(12.0);
                ui.horizontal_wrapped(|ui| {
                    let other = secondary_button(ui, "On another device");
                    access_label(ui.ctx(), other.id, "On another device");
                    if other.clicked() {
                        self.focus_paste_invite = true;
                    }
                    let here = primary_button(ui, "On this computer");
                    access_label(ui.ctx(), here.id, "On this computer");
                    if here.clicked() {
                        self.first_run_pick = true;
                        actions.push(Command::PickFolder);
                    }
                    let qr = secondary_button(ui, "Show my QR code");
                    access_label(ui.ctx(), qr.id, "Show my QR code");
                    if qr.clicked() {
                        actions.push(Command::GenerateQr);
                    }
                });
                ui.add_space(8.0);
            });
            ui.add_space(16.0);
        }
        if setup == "ready" && !self.state.rows.is_empty() {
            section_header(ui, "Your devices");
            let rows = std::mem::take(&mut self.state.rows);
            let count = rows.len();
            card(ui, |ui| {
                for (index, row) in rows.iter().enumerate() {
                    ui.add_space(4.0);
                    ui.horizontal(|ui| {
                        ui.set_min_height(36.0);
                        let connected = row.presence.starts_with("Connected");
                        status_dot(ui, if connected { dot_green(dark) } else { dot_grey() });
                        ui.vertical(|ui| {
                            ui.label(egui::RichText::new(&row.name).size(14.0).family(semibold_family()));
                            let presence_caption = if row.presence.is_empty() {
                                "Never connected".to_string()
                            } else {
                                row.presence.clone()
                            };
                            ui.label(egui::RichText::new(presence_caption).size(12.5).color(caption_color(dark)));
                        });
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let dots = dots_button(ui, egui::Id::new(("device-actions", &row.id)), &format!("More actions for {}", row.name));
                            let popup_id = ui.make_persistent_id(format!("overflow-{}", row.id));
                            if dots.clicked() {
                                ui.memory_mut(|mem| mem.toggle_popup(popup_id));
                            }
                            let mut rename_clicked = false;
                            egui::popup::popup_below_widget(ui, popup_id, &dots, egui::popup::PopupCloseBehavior::CloseOnClick, |ui| {
                                let rename_item = ui.button("Rename");
                                access_label(ui.ctx(), rename_item.id, &format!("Rename {}", row.name));
                                if rename_item.clicked() {
                                    rename_clicked = true;
                                }
                            });
                            if rename_clicked {
                                ui.memory_mut(|mem| mem.close_popup());
                                self.rename_buffer = row.name.clone();
                                self.modal = Modal::Rename { canonical: row.id.clone(), original: row.name.clone() };
                            }
                            let folders_button = secondary_button(ui, "Choose folders");
                            access_label(ui.ctx(), folders_button.id, &format!("Choose folders for {}", row.name));
                            if folders_button.clicked() {
                                actions.push(Command::LoadFolderRows { canonical: row.id.clone(), display: row.name.clone() });
                            }
                        });
                    });
                    ui.add_space(4.0);
                    if index + 1 < count {
                        card_separator(ui);
                    }
                }
            });
            self.state.rows = rows;
            ui.add_space(16.0);
        }
        if setup == "ready" {
            let peers: Vec<(String, bool, String)> = self
                .state
                .peers
                .iter()
                .filter(|(name, _, _)| !self.state.rows.iter().any(|r| r.name == *name))
                .cloned()
                .collect();
            if !peers.is_empty() {
                section_header(ui, "Nearby on Tailscale");
                let count = peers.len();
                card(ui, |ui| {
                    for (index, (name, online, _address)) in peers.iter().enumerate() {
                        ui.add_space(4.0);
                        ui.horizontal(|ui| {
                            ui.set_min_height(36.0);
                            ui.vertical(|ui| {
                                ui.label(egui::RichText::new(name).size(14.0).family(semibold_family()));
                                let caption = if *online { "On your tailnet" } else { "Offline" };
                                ui.label(egui::RichText::new(caption).size(12.5).color(caption_color(dark)));
                            });
                            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                let connect_button = primary_button(ui, "Connect");
                                access_label(ui.ctx(), connect_button.id, &format!("Connect {}", name));
                                if connect_button.clicked() {
                                    actions.push(Command::ResolvePeer(name.clone()));
                                }
                            });
                        });
                        ui.add_space(4.0);
                        if index + 1 < count {
                            card_separator(ui);
                        }
                    }
                });
                ui.add_space(16.0);
            }
        }
        if setup == "ready" {
            section_header(ui, "Invite a device");
            card(ui, |ui| {
                ui.add_space(4.0);
                ui.horizontal(|ui| {
                    ui.set_min_height(36.0);
                    ui.label(egui::RichText::new("Share this computer").size(14.0));
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if !first_run {
                            let qr_button = secondary_button(ui, "Show my QR code");
                            access_label(ui.ctx(), qr_button.id, "Show my QR code");
                            if qr_button.clicked() {
                                actions.push(Command::GenerateQr);
                            }
                        }
                        let copied = self.copied_at.map(|t| t.elapsed() < std::time::Duration::from_secs(2)).unwrap_or(false);
                        let label = if copied { "Copied" } else { "Copy invite link" };
                        let copy_button = secondary_button(ui, label);
                        access_label(ui.ctx(), copy_button.id, "Copy invite link");
                        if copy_button.clicked() {
                            actions.push(Command::GenerateInvite);
                        }
                    });
                });
                ui.add_space(4.0);
                card_separator(ui);
                ui.add_space(4.0);
                ui.horizontal(|ui| {
                    ui.set_min_height(36.0);
                    ui.label(egui::RichText::new("Paste an invite link").size(14.0));
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        let review_button = primary_button(ui, "Review");
                        access_label(ui.ctx(), review_button.id, "Review pasted invite");
                        let paste_response = ui.add(
                            egui::TextEdit::singleline(&mut self.paste_buffer)
                                .desired_width(200.0)
                                .hint_text("roosync://pair/..."),
                        );
                        access_label(ui.ctx(), paste_response.id, "Paste invite link");
                        access_text_value(ui, paste_response.id, &mut self.paste_buffer);
                        if self.focus_paste_invite {
                            paste_response.request_focus();
                            paste_response.scroll_to_me(Some(egui::Align::Center));
                            self.focus_paste_invite = false;
                        }
                        if review_button.clicked() && !self.paste_buffer.trim().is_empty() {
                            match roosync::invite::parse_invite(self.paste_buffer.trim()) {
                                Ok(invite) => {
                                    self.paste_buffer.clear();
                                    actions.push(Command::ReviewInvite(invite));
                                }
                                Err(e) => {
                                    self.state.status_line = format!("This is not a valid RooSync pairing invite: {}", e);
                                }
                            }
                        }
                    });
                });
                ui.add_space(4.0);
            });
        }
        for command in actions {
            self.send(command);
        }
    }

    fn activity_screen(&mut self, ui: &mut egui::Ui) {
        let dark = ui.visuals().dark_mode;
        let mut actions: Vec<Command> = Vec::new();
        ui.horizontal(|ui| {
            ui.label(egui::RichText::new("Activity").size(13.0).family(semibold_family()).color(caption_color(dark)));
        });
        ui.add_space(4.0);
        if self.state.activities.is_empty() {
            card(ui, |ui| {
                ui.add_space(8.0);
                ui.label(egui::RichText::new("No sync activity yet.").size(14.0).color(caption_color(dark)));
                ui.add_space(8.0);
            });
        } else {
            let activities = self.state.activities.clone();
            card(ui, |ui| {
                for (index, activity) in activities.iter().enumerate() {
                    ui.add_space(4.0);
                    ui.horizontal(|ui| {
                        ui.vertical(|ui| {
                            ui.label(egui::RichText::new(&activity.title).size(13.5).family(semibold_family()));
                            ui.label(egui::RichText::new(&activity.detail).size(12.0).color(caption_color(dark)));
                            if !activity.when.is_empty() {
                                ui.label(egui::RichText::new(&activity.when).size(11.5).color(caption_color(dark)));
                            }
                        });
                        if let Some(action) = &activity.action {
                            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                if let Some(folder_id) = action.strip_prefix("Open folder:") {
                                    if let Some(row) = self.state.folders.iter().find(|row| row.id == folder_id) {
                                        let button = secondary_button(ui, "Open folder");
                                        access_label(ui.ctx(), button.id, &format!("Open {}", row.label));
                                        if button.clicked() {
                                            let target = if row.resolved_path.is_empty() { row.path.clone() } else { row.resolved_path.clone() };
                                            actions.push(Command::OpenFolder(target));
                                        }
                                    }
                                } else if let Some(folder_id) = action.strip_prefix("Review conflicts:") {
                                    if let Some(row) = self.state.folders.iter().find(|row| row.id == folder_id) {
                                        let button = secondary_button(ui, "Review conflicts");
                                        access_label(ui.ctx(), button.id, &format!("Review conflicts in {}", row.label));
                                        if button.clicked() {
                                            let target = if row.resolved_path.is_empty() { row.path.clone() } else { row.resolved_path.clone() };
                                            actions.push(Command::LoadConflicts { id: row.id.clone(), label: row.label.clone(), path: target });
                                        }
                                    }
                                }
                            });
                        }
                    });
                    ui.add_space(4.0);
                    if index + 1 < activities.len() {
                        card_separator(ui);
                    }
                }
            });
        }
        for command in actions {
            self.send(command);
        }
    }

    fn folders_screen(&mut self, ui: &mut egui::Ui) {
        let dark = ui.visuals().dark_mode;
        let mut actions: Vec<Command> = Vec::new();
        ui.horizontal(|ui| {
            ui.label(egui::RichText::new("Folder status").size(13.0).family(semibold_family()).color(caption_color(dark)));
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let sync_all = secondary_button(ui, "Sync all now");
                access_label(ui.ctx(), sync_all.id, "Sync all now");
                if sync_all.clicked() {
                    actions.push(Command::SyncAll);
                }
            });
        });
        ui.add_space(4.0);
        if self.state.folders.is_empty() {
            card(ui, |ui| {
                ui.add_space(8.0);
                ui.label(egui::RichText::new("No folders yet. Share a folder with a device and it shows up here.").size(14.0).color(caption_color(dark)));
                ui.add_space(8.0);
            });
        } else {
            let rows = std::mem::take(&mut self.state.folders);
            let count = rows.len();
            let mut conflict_open: Option<(String, String, String)> = None;
            let mut ignores_open: Option<(String, String)> = None;
            let mut transfers_open: Option<(String, String)> = None;
            card(ui, |ui| {
                for (index, row) in rows.iter().enumerate() {
                    ui.add_space(4.0);
                    ui.horizontal(|ui| {
                        ui.set_min_height(36.0);
                        let failing = row.summary == "Error" || row.detail.contains("Couldn't");
                        let syncing = !row.paused && row.status.syncing();
                        let dot = if failing {
                            destructive_color(dark)
                        } else if syncing {
                            accent(dark)
                        } else if !self.state.cache_stale && folder_freshly_confirmed(row, roosync::status::now_seconds()) {
                            dot_green(dark)
                        } else {
                            dot_grey()
                        };
                        status_dot(ui, dot);
                        ui.vertical(|ui| {
                            ui.horizontal(|ui| {
                                ui.label(egui::RichText::new(&row.label).size(14.0).family(semibold_family()));
                                ui.label(egui::RichText::new(&row.summary).size(12.5).color(caption_color(dark)));
                            });
                            if !row.paused && !failing && row.status.transferring() && row.status.need_bytes > 0 {
                                ui.add(
                                    egui::ProgressBar::new(row.status.fraction_complete())
                                        .desired_height(6.0)
                                        .desired_width(180.0),
                                );
                                ui.label(
                                    egui::RichText::new(format!(
                                        "{}% \u{00b7} {} left",
                                        row.status.percent_complete(),
                                        roosync::status::format_bytes(row.status.need_bytes)
                                    ))
                                    .size(12.5)
                                    .color(caption_color(dark)),
                                );
                            } else if !row.detail.is_empty() {
                                ui.label(egui::RichText::new(&row.detail).size(12.5).color(caption_color(dark)));
                            }
                            for line in fresh_peer_lines(row, roosync::status::now_seconds()).iter().take(3) {
                                ui.label(egui::RichText::new(line).size(12.5).color(caption_color(dark)));
                            }
                        });
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let dots = dots_button(ui, egui::Id::new(("folder-actions", &row.id)), &format!("More actions for folder {}", row.label));
                            let popup_id = ui.make_persistent_id(format!("folder-overflow-{}", row.id));
                            if dots.clicked() {
                                ui.memory_mut(|mem| mem.toggle_popup(popup_id));
                            }
                            let mut rescan_clicked = false;
                            let mut ignores_clicked = false;
                            let mut open_clicked = false;
                            let mut transfers_clicked = false;
                            let mut add_file_clicked = false;
                            egui::popup::popup_below_widget(ui, popup_id, &dots, egui::popup::PopupCloseBehavior::CloseOnClick, |ui| {
                                if !self.state.cache_stale {
                                    let rescan_item = ui.button("Rescan now");
                                    access_label(ui.ctx(), rescan_item.id, &format!("Rescan {}", row.label));
                                    if rescan_item.clicked() {
                                        rescan_clicked = true;
                                    }
                                    let ignores_item = ui.button("Ignore patterns");
                                    access_label(ui.ctx(), ignores_item.id, &format!("Ignore patterns for {}", row.label));
                                    if ignores_item.clicked() {
                                        ignores_clicked = true;
                                    }
                                }
                                let transfers_item = ui.button("Transfers");
                                access_label(ui.ctx(), transfers_item.id, "Transfers");
                                if transfers_item.clicked() {
                                    transfers_clicked = true;
                                }
                                if !self.state.cache_stale && !row.paused && matches!(row.folder_type.as_str(), "sendreceive" | "sendonly") {
                                    let add_item = ui.button("Add a file");
                                    access_label(ui.ctx(), add_item.id, &format!("Add a file to {}", row.label));
                                    if add_item.clicked() {
                                        add_file_clicked = true;
                                    }
                                }
                                let open_item = ui.button("Open folder");
                                access_label(ui.ctx(), open_item.id, &format!("Open {}", row.label));
                                if open_item.clicked() {
                                    open_clicked = true;
                                }
                            });
                            if rescan_clicked || ignores_clicked || transfers_clicked || add_file_clicked || open_clicked {
                                ui.memory_mut(|mem| mem.close_popup());
                            }
                            if rescan_clicked {
                                actions.push(Command::RescanFolder(row.id.clone()));
                            }
                            if ignores_clicked {
                                ignores_open = Some((row.id.clone(), row.label.clone()));
                            }
                            if transfers_clicked {
                                transfers_open = Some((row.id.clone(), row.label.clone()));
                            }
                            if add_file_clicked {
                                actions.push(Command::PickFileForFolder { id: row.id.clone() });
                            }
                            if open_clicked {
                                let target = if row.resolved_path.is_empty() { row.path.clone() } else { row.resolved_path.clone() };
                                actions.push(Command::OpenFolder(target));
                            }
                            if !self.state.cache_stale {
                                let pause_label = if row.paused { "Resume" } else { "Pause" };
                                let pause_button = secondary_button(ui, pause_label);
                                access_label(ui.ctx(), pause_button.id, &format!("{} {}", pause_label, row.label));
                                if pause_button.clicked() {
                                    actions.push(Command::PauseFolder { id: row.id.clone(), paused: !row.paused });
                                }
                            }
                            let conflicts = self.conflict_files.get(&row.id).map(|f| f.len()).unwrap_or(row.conflict_count);
                            if conflicts > 0 {
                                let text = if conflicts == 1 { "1 conflict".to_string() } else { format!("{} conflicts", conflicts) };
                                let conflict_button = secondary_button(ui, &text);
                                access_label(ui.ctx(), conflict_button.id, &format!("Conflicts for {}", row.label));
                                if conflict_button.clicked() {
                                    let conflict_path = if row.resolved_path.is_empty() { row.path.clone() } else { row.resolved_path.clone() };
                                    conflict_open = Some((row.id.clone(), row.label.clone(), conflict_path));
                                }
                            }
                        });
                    });
                    ui.add_space(4.0);
                    if index + 1 < count {
                        card_separator(ui);
                    }
                }
            });
            self.state.folders = rows;
            if let Some((id, label, path)) = conflict_open {
                actions.push(Command::LoadConflicts { id, label, path });
            }
            if let Some((id, label)) = ignores_open {
                actions.push(Command::LoadIgnores { id, label });
            }
            if let Some((folder_id, label)) = transfers_open {
                self.modal = Modal::Transfers { folder_id, label };
            }
        }
        for command in actions {
            self.send(command);
        }
    }

    fn settings_screen(&mut self, ui: &mut egui::Ui) {
        let dark = ui.visuals().dark_mode;
        let mut actions: Vec<Command> = Vec::new();

        section_header(ui, "When to sync");
        card(ui, |ui| {
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.set_min_height(36.0);
                ui.label(egui::RichText::new("Sync").size(14.0));
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let enabled = self.state.settings.schedule_enabled;
                    let current = if enabled {
                        format!(
                            "During set hours, {} to {}",
                            roosync::settings::clock12(self.state.settings.window_start_minutes),
                            roosync::settings::clock12(self.state.settings.window_end_minutes)
                        )
                    } else {
                        "Anytime".to_string()
                    };
                    let mut choice = if enabled { 1 } else { 0 };
                    chooser(ui, "when-to-sync", &current, &format!("When to sync, currently {}", current), |ui| {
                        if ui.selectable_value(&mut choice, 0, "Anytime").clicked() {
                            ui.memory_mut(|mem| mem.close_popup());
                        }
                        if ui.selectable_value(&mut choice, 1, "During set hours").clicked() {
                            ui.memory_mut(|mem| mem.close_popup());
                        }
                    });
                    if choice == 0 && enabled {
                        actions.push(Command::ToggleSchedule(false));
                    }
                    if choice == 1 && !enabled {
                        actions.push(Command::ToggleSchedule(true));
                    }
                    if enabled {
                        let edit = secondary_button(ui, "Edit hours");
                        access_label(ui.ctx(), edit.id, "Edit hours");
                        if edit.clicked() {
                            self.modal = Modal::Hours {
                                start: format!("{:02}:{:02}", self.state.settings.window_start_minutes / 60, self.state.settings.window_start_minutes % 60),
                                end: format!("{:02}:{:02}", self.state.settings.window_end_minutes / 60, self.state.settings.window_end_minutes % 60),
                            };
                        }
                    }
                });
            });
            ui.add_space(4.0);
            if self.state.has_battery {
                card_separator(ui);
                ui.add_space(4.0);
                ui.horizontal(|ui| {
                    ui.set_min_height(36.0);
                    ui.label(egui::RichText::new("Wait until plugged in").size(14.0));
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        let on = self.state.settings.wait_for_power;
                        let response = switch_widget(ui, on, "Toggle wait until plugged in");
                        if response.clicked() {
                            actions.push(Command::TogglePower(!on));
                        }
                    });
                });
                ui.add_space(4.0);
            }
        });
        ui.add_space(16.0);

        section_header(ui, "Speed");
        card(ui, |ui| {
            for (index, upload) in [true, false].iter().enumerate() {
                ui.add_space(4.0);
                ui.horizontal(|ui| {
                    ui.set_min_height(36.0);
                    let (title, kbps) = if *upload {
                        ("Upload speed", self.state.send_kbps)
                    } else {
                        ("Download speed", self.state.recv_kbps)
                    };
                    ui.label(egui::RichText::new(title).size(14.0));
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        let current = match kbps {
                            0 => "No limit".to_string(),
                            1024 => "Gentle, 1 MB/s".to_string(),
                            5120 => "Balanced, 5 MB/s".to_string(),
                            other => format!("Custom, {} KB/s", other),
                        };
                        let mut pick: i64 = -1;
                        let speed_label = if *upload { "Change upload speed" } else { "Change download speed" };
                        chooser(ui, &format!("speed-{}", upload), &current, &format!("{}, currently {}", speed_label, current), |ui| {
                            for (label, value) in [("No limit", 0i64), ("Gentle, 1 MB/s", 1024), ("Balanced, 5 MB/s", 5120)] {
                                if ui.selectable_label(kbps == value, label).clicked() {
                                    pick = value;
                                    ui.memory_mut(|mem| mem.close_popup());
                                }
                            }
                            if ui.selectable_label(false, "Custom...").clicked() {
                                pick = -2;
                                ui.memory_mut(|mem| mem.close_popup());
                            }
                        });
                        if pick >= 0 {
                            actions.push(Command::SetSpeed { upload: *upload, kbps: pick });
                        } else if pick == -2 {
                            self.modal = Modal::Speed { upload: *upload, custom: String::new() };
                        }
                    });
                });
                ui.add_space(4.0);
                if index == 0 {
                    card_separator(ui);
                }
            }
        });
        ui.add_space(16.0);

        section_header(ui, "Finding your devices");
        card(ui, |ui| {
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.set_min_height(36.0);
                ui.label(egui::RichText::new("Find devices on this network").size(14.0));
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let on = self.state.local_announce;
                    let response = switch_widget(ui, on, "Toggle find devices on this network");
                    if response.clicked() {
                        actions.push(Command::ToggleLocalAnnounce(!on));
                    }
                });
            });
            ui.add_space(4.0);
            card_separator(ui);
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.set_min_height(36.0);
                ui.label(egui::RichText::new("Use relays when a direct link fails").size(14.0));
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let on = self.state.relays;
                    let response = switch_widget(ui, on, "Toggle use relays");
                    if response.clicked() && !(!on && self.state.settings.lan_only) {
                        actions.push(Command::ToggleRelays(!on));
                    }
                });
            });
            ui.add_space(4.0);
            card_separator(ui);
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.set_min_height(36.0);
                ui.vertical(|ui| {
                    ui.label(egui::RichText::new("Only sync on this network").size(14.0));
                    ui.label(
                        egui::RichText::new("Devices outside this network become unreachable, including over Tailscale.")
                            .size(12.5)
                            .color(caption_color(dark)),
                    );
                });
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let on = self.state.settings.lan_only;
                    let response = switch_widget(ui, on, "Toggle only sync on this network");
                    if response.clicked() {
                        actions.push(Command::ToggleLan(!on));
                    }
                });
            });
            ui.add_space(4.0);
            card_separator(ui);
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.set_min_height(36.0);
                ui.vertical(|ui| {
                    ui.label(egui::RichText::new("Treat this connection as metered").size(14.0));
                    ui.label(egui::RichText::new("Automatic is conservative when the system does not report cost.").size(12.5).color(caption_color(dark)));
                });
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let current = match self.state.settings.connection_metered {
                        Some(true) => "Metered",
                        Some(false) => "Not metered",
                        None => "Automatic",
                    };
                    let mut choice: Option<Option<bool>> = None;
                    chooser(ui, "connection-metered", current, &format!("Treat this connection as metered, currently {}", current), |ui| {
                        for (label, value) in [("Automatic", None), ("Metered", Some(true)), ("Not metered", Some(false))] {
                            if ui.selectable_label(self.state.settings.connection_metered == value, label).clicked() {
                                choice = Some(value);
                                ui.memory_mut(|mem| mem.close_popup());
                            }
                        }
                    });
                    if let Some(value) = choice {
                        actions.push(Command::SetConnectionMetered(value));
                    }
                });
            });
            ui.add_space(4.0);
        });
        ui.add_space(16.0);

        section_header(ui, "This computer");
        card(ui, |ui| {
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.set_min_height(36.0);
                ui.label(egui::RichText::new("Name").size(14.0));
                ui.label(egui::RichText::new(&self.state.my_name).size(14.0).color(caption_color(dark)));
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let name_change = secondary_button(ui, "Change");
                    access_label(ui.ctx(), name_change.id, "Change this computer's name");
                    if name_change.clicked() {
                        self.rename_buffer = self.state.my_name.clone();
                        self.modal = Modal::RenameSelf { original: self.state.my_name.clone() };
                    }
                });
            });
            ui.add_space(4.0);
            card_separator(ui);
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.set_min_height(36.0);
                ui.label(egui::RichText::new("Device ID").size(14.0));
                let short_id: String = self.state.my_id.chars().take(15).collect();
                ui.label(egui::RichText::new(format!("{}\u{2026}", short_id)).size(14.0).color(caption_color(dark)).monospace());
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let copied = self.copied_id_at.map(|t| t.elapsed() < std::time::Duration::from_secs(2)).unwrap_or(false);
                    let label = if copied { "Copied" } else { "Copy ID" };
                    let copy_button = secondary_button(ui, label);
                    access_label(ui.ctx(), copy_button.id, if copied { "Copied" } else { "Copy device ID" });
                    if copy_button.clicked() && !self.state.my_id.is_empty() {
                        self.pending_copy = Some(self.state.my_id.clone());
                        self.copied_id_at = Some(std::time::Instant::now());
                    }
                });
            });
            ui.add_space(4.0);
            card_separator(ui);
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.set_min_height(36.0);
                ui.label(egui::RichText::new("Start at sign-in").size(14.0));
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let registered = self.state.agent_registered;
                    let response = switch_widget(ui, registered, "Toggle start at sign-in");
                    if response.clicked() {
                        actions.push(Command::ToggleRegister(!registered));
                    }
                });
            });
            ui.add_space(4.0);
            if cfg!(any(target_os = "linux", target_os = "macos", target_os = "windows")) {
                card_separator(ui);
                ui.add_space(4.0);
                ui.horizontal(|ui| {
                    ui.set_min_height(36.0);
                    ui.vertical(|ui| {
                        ui.label(egui::RichText::new("Invite links").size(14.0));
                        ui.label(egui::RichText::new("Open roosync:// pairing invites with this app.").size(12.5).color(caption_color(dark)));
                    });
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        let button = secondary_button(ui, "Set up");
                        access_label(ui.ctx(), button.id, "Open invite links with RooSync");
                        if button.clicked() {
                            actions.push(Command::RegisterLinks);
                        }
                    });
                });
                ui.add_space(4.0);
            }
        });
        ui.add_space(16.0);

        section_header(ui, "Advanced");
        card(ui, |ui| {
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.set_min_height(36.0);
                ui.vertical(|ui| {
                    ui.label(egui::RichText::new("Advanced settings").size(14.0));
                    ui.label(egui::RichText::new("Opens the Syncthing web interface.").size(12.5).color(caption_color(dark)));
                });
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let open_button = secondary_button(ui, "Open");
                    access_label(ui.ctx(), open_button.id, "Advanced settings");
                    if open_button.clicked() {
                        actions.push(Command::OpenAdvanced);
                    }
                });
            });
            ui.add_space(4.0);
            card_separator(ui);
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.set_min_height(36.0);
                ui.vertical(|ui| {
                    ui.label(egui::RichText::new("Syncthing logs").size(14.0));
                    ui.label(egui::RichText::new("Engine messages from this computer.").size(12.5).color(caption_color(dark)));
                });
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let view_button = secondary_button(ui, "View");
                    access_label(ui.ctx(), view_button.id, "View Syncthing logs");
                    if view_button.clicked() {
                        actions.push(Command::LoadLogs);
                    }
                });
            });
            ui.add_space(4.0);
        });
        let status_text = self.status_text().to_string();
        if !status_text.is_empty() {
            ui.add_space(12.0);
            ui.label(egui::RichText::new(status_text).size(12.5).color(caption_color(dark)));
        }
        for command in actions {
            self.send(command);
        }
    }
}

fn home_relative(path: &str) -> String {
    static HOME: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    let home = HOME.get_or_init(|| std::env::var_os("HOME").map(|h| h.to_string_lossy().to_string()));
    if let Some(home) = home {
        if path == home {
            return "~".to_string();
        }
        if let Some(rest) = path.strip_prefix(&format!("{}/", home.trim_end_matches('/'))) {
            return format!("~/{}", rest);
        }
    }
    path.to_string()
}

impl RoosyncApp {
    fn folder_display(row: &roosync::pair::FolderRow) -> String {
        if !row.folder.label.is_empty() {
            row.folder.label.clone()
        } else if row.new_path {
            std::path::Path::new(&row.folder.path)
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_else(|| row.folder.path.clone())
        } else {
            row.folder.id.clone()
        }
    }

    fn add_share_path(&mut self, path: &str) {
        if self.share_rows.iter().any(|r| roosync::pair::same_resolved_path(&r.row.folder.resolved_path, path)) {
            return;
        }
        let row = roosync::pair::FolderRow {
            folder: roosync::pair::FolderEntry {
                id: String::new(),
                label: String::new(),
                path: path.to_string(),
                resolved_path: path.to_string(),
                folder_type: String::new(),
                devices: Vec::new(),
            },
            row: format!("new folder at {}", path),
            key: format!("new:{}", path),
            shared: false,
            new_path: true,
        };
        self.share_rows.push(ShareRow {
            row,
            needs_password: false,
            checked: true,
            password: String::new(),
        });
    }

    fn show_modals(&mut self, ctx: &egui::Context) {
        if matches!(self.modal, Modal::None) {
            return;
        }
        let dark = ctx.style().visuals.dark_mode;
        let mut outcome: Option<String> = None;
        match &mut self.modal {
            Modal::Review { invite, warning } => {
                egui::Modal::new(egui::Id::new("modal-review")).show(ctx, |ui| {
                    ui.set_max_width(440.0);
                    ui.set_min_width(400.0);
                    ui.label(egui::RichText::new("Connect with this device?").size(17.0).family(semibold_family()));
                    ui.add_space(12.0);
                    ui.label(egui::RichText::new("Syncthing ID").size(12.5).color(caption_color(dark)));
                    ui.label(egui::RichText::new(&invite.id).monospace().size(13.0));
                    ui.add_space(8.0);
                    ui.label(egui::RichText::new("Fingerprint").size(12.5).color(caption_color(dark)));
                    ui.label(egui::RichText::new(invite.fingerprint()).size(14.0));
                    ui.add_space(8.0);
                    ui.label(egui::RichText::new("Tailnet endpoint").size(12.5).color(caption_color(dark)));
                    ui.label(egui::RichText::new(invite.endpoint()).size(14.0));
                    ui.add_space(12.0);
                    ui.label(egui::RichText::new("Only continue if you expected this exact invite. The other device still has to approve this one, and folders are shared explicitly.").size(14.0));
                    if !warning.is_empty() {
                        ui.add_space(8.0);
                        ui.label(egui::RichText::new(warning.as_str()).size(12.5).color(caption_color(dark)));
                    }
                    ui.add_space(16.0);
                    ui.horizontal(|ui| {
                        if ui.button(egui::RichText::new("Cancel").size(14.0)).clicked() {
                            outcome = Some("cancel".to_string());
                        }
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let connect = primary_button(ui, "Connect");
                            access_label(ui.ctx(), connect.id, "Connect");
                            if connect.clicked() {
                                outcome = Some("connect".to_string());
                            }
                        });
                    });
                });
            }
            Modal::ChooseFolders { canonical, display } => {
                let display = display.clone();
                let canonical_owned = canonical.clone();
                let _ = canonical_owned;
                egui::Modal::new(egui::Id::new("modal-folders")).show(ctx, |ui| {
                    ui.set_max_width(480.0);
                    ui.set_min_width(420.0);
                    ui.label(egui::RichText::new(format!("Which folders should {} get?", display)).size(17.0).family(semibold_family()));
                    ui.add_space(4.0);
                    ui.label(egui::RichText::new("Check folders to share, then Share.").size(12.5).color(caption_color(dark)));
                    ui.add_space(12.0);
                    let already: Vec<String> = self.share_rows.iter().filter(|r| r.row.shared).map(|r| Self::folder_display(&r.row)).collect();
                    let count = self.share_rows.len();
                    for idx in 0..count {
                        if self.share_rows[idx].row.shared {
                            continue;
                        }
                        let name = Self::folder_display(&self.share_rows[idx].row);
                        let path_caption = home_relative(&self.share_rows[idx].row.folder.path);
                        let mut checked = self.share_rows[idx].checked;
                        ui.horizontal(|ui| {
                            square_checkbox(ui, &mut checked, &format!("Share {}", name));
                            ui.vertical(|ui| {
                                ui.label(egui::RichText::new(&name).size(14.0));
                                ui.label(egui::RichText::new(path_caption).size(12.5).color(caption_color(dark)));
                            });
                        });
                        if checked != self.share_rows[idx].checked {
                            self.share_rows[idx].checked = checked;
                        }
                        if self.share_rows[idx].needs_password && self.share_rows[idx].checked {
                            ui.horizontal(|ui| {
                                ui.add_space(24.0);
                                ui.label(egui::RichText::new("Folder password").size(14.0));
                                let edit = egui::TextEdit::singleline(&mut self.share_rows[idx].password).password(true).desired_width(180.0);
                                let password_response = ui.add(edit);
                                access_label(ui.ctx(), password_response.id, "Folder password");
                                access_text_value(ui, password_response.id, &mut self.share_rows[idx].password);
                            });
                            ui.add_space(4.0);
                        }
                    }
                    if !already.is_empty() {
                        ui.add_space(8.0);
                        ui.label(egui::RichText::new(format!("Already shared: {}", already.join(", "))).size(12.5).color(caption_color(dark)));
                    }
                    ui.add_space(8.0);
                    let add_button = secondary_button(ui, "Add another folder");
                    access_label(ui.ctx(), add_button.id, "Add another folder");
                    if add_button.clicked() {
                        outcome = Some("pick-add".to_string());
                    }
                    let manual = ui.add(egui::Button::new(egui::RichText::new("Enter a path manually").size(12.5).color(caption_color(dark))).frame(false));
                    access_label(ui.ctx(), manual.id, "Enter a path manually");
                    if manual.clicked() {
                        outcome = Some("browse".to_string());
                    }
                    ui.add_space(12.0);
                    let chosen = self.share_rows.iter().filter(|r| r.checked && !r.row.shared).count();
                    ui.horizontal(|ui| {
                        if ui.button(egui::RichText::new("Not now").size(14.0)).clicked() {
                            outcome = Some("cancel".to_string());
                        }
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let label = if chosen == 1 { "Share 1 folder".to_string() } else { format!("Share {} folders", chosen) };
                            let share = primary_button_enabled(ui, &label, chosen > 0);
                            access_label(ui.ctx(), share.id, "Share");
                            if share.clicked() {
                                outcome = Some("share-folders".to_string());
                            }
                        });
                    });
                });
            }
            Modal::Browse { .. } => {
                egui::Modal::new(egui::Id::new("modal-browse")).show(ctx, |ui| {
                    ui.set_max_width(440.0);
                    ui.label(egui::RichText::new("Share another folder").size(17.0).family(semibold_family()));
                    ui.add_space(12.0);
                    ui.horizontal(|ui| {
                        ui.label(egui::RichText::new("Folder path").size(14.0));
                        let browse_response = ui.add(egui::TextEdit::singleline(&mut self.browse_buffer).desired_width(220.0));
                        access_text_value(ui, browse_response.id, &mut self.browse_buffer);
                        access_label(ui.ctx(), browse_response.id, "Folder path");
                    });
                    ui.add_space(16.0);
                    ui.horizontal(|ui| {
                        if ui.button(egui::RichText::new("Back").size(14.0)).clicked() {
                            outcome = Some("back-to-folders".to_string());
                        }
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let add = primary_button_enabled(ui, "Add", !self.browse_buffer.trim().is_empty());
                            access_label(ui.ctx(), add.id, "Add");
                            if add.clicked() {
                                outcome = Some("add-path".to_string());
                            }
                        });
                    });
                });
            }
            Modal::Rename { original, .. } | Modal::RenameSelf { original } => {
                let unchanged_probe = self.rename_buffer.trim().is_empty() || self.rename_buffer.trim() == original.trim();
                egui::Modal::new(egui::Id::new("modal-rename")).show(ctx, |ui| {
                    ui.set_max_width(440.0);
                    ui.label(egui::RichText::new("Rename this device").size(17.0).family(semibold_family()));
                    ui.add_space(12.0);
                    let rename_response = ui.add(egui::TextEdit::singleline(&mut self.rename_buffer).desired_width(240.0));
                    access_text_value(ui, rename_response.id, &mut self.rename_buffer);
                    access_label(ui.ctx(), rename_response.id, "Device name");
                    if unchanged_probe {
                        ui.add_space(4.0);
                        ui.label(egui::RichText::new("Enter a new name to save.").size(12.5).color(caption_color(dark)));
                    }
                    ui.add_space(16.0);
                    ui.horizontal(|ui| {
                        if ui.button(egui::RichText::new("Cancel").size(14.0)).clicked() {
                            outcome = Some("cancel".to_string());
                        }
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let save = primary_button_enabled(ui, "Save", !unchanged_probe);
                            access_label(ui.ctx(), save.id, "Save");
                            if save.clicked() {
                                outcome = Some("save-rename".to_string());
                            }
                        });
                    });
                });
            }
            Modal::Hours { start, end } => {
                egui::Modal::new(egui::Id::new("modal-hours")).show(ctx, |ui| {
                    ui.set_max_width(440.0);
                    ui.label(egui::RichText::new("When to sync").size(17.0).family(semibold_family()));
                    ui.add_space(12.0);
                    ui.horizontal(|ui| {
                        ui.label(egui::RichText::new("From").size(14.0));
                        let start_response = ui.add(egui::TextEdit::singleline(start).desired_width(60.0).hint_text("23:00"));
                        access_label(ui.ctx(), start_response.id, "From, 24-hour, for example 23:00");
                        access_text_value(ui, start_response.id, start);
                        ui.label(egui::RichText::new("Until").size(14.0));
                        let end_response = ui.add(egui::TextEdit::singleline(end).desired_width(60.0).hint_text("07:00"));
                        access_label(ui.ctx(), end_response.id, "Until");
                        access_text_value(ui, end_response.id, end);
                    });
                    ui.add_space(4.0);
                    ui.label(egui::RichText::new("24-hour times. Start equal to end means all day. Windows may cross midnight.").size(12.5).color(caption_color(dark)));
                    ui.add_space(16.0);
                    ui.horizontal(|ui| {
                        if ui.button(egui::RichText::new("Cancel").size(14.0)).clicked() {
                            outcome = Some("cancel".to_string());
                        }
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let save = primary_button(ui, "Save");
                            access_label(ui.ctx(), save.id, "Save");
                            if save.clicked() {
                                outcome = Some("save-hours".to_string());
                            }
                        });
                    });
                });
            }
            Modal::Speed { upload, custom } => {
                let is_upload = *upload;
                egui::Modal::new(egui::Id::new("modal-speed")).show(ctx, |ui| {
                    ui.set_max_width(440.0);
                    ui.label(egui::RichText::new(if is_upload { "Custom upload speed" } else { "Custom download speed" }).size(17.0).family(semibold_family()));
                    ui.add_space(12.0);
                    ui.horizontal(|ui| {
                        ui.label(egui::RichText::new("Kilobytes per second").size(14.0));
                        let custom_response = ui.add(egui::TextEdit::singleline(custom).desired_width(90.0));
                        access_label(ui.ctx(), custom_response.id, "Custom speed in KB/s");
                        access_text_value(ui, custom_response.id, custom);
                    });
                    ui.add_space(16.0);
                    ui.horizontal(|ui| {
                        if ui.button(egui::RichText::new("Cancel").size(14.0)).clicked() {
                            outcome = Some("cancel".to_string());
                        }
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let set = primary_button(ui, "Set");
                            access_label(ui.ctx(), set.id, "Set");
                            if set.clicked() {
                                outcome = Some("speed-custom".to_string());
                            }
                        });
                    });
                });
            }
            Modal::Ignores { id, label, text, preview } => {
                let folder_id = id.clone();
                egui::Modal::new(egui::Id::new("modal-ignores")).show(ctx, |ui| {
                    ui.set_max_width(500.0);
                    ui.set_min_width(420.0);
                    ui.label(egui::RichText::new(format!("Ignore patterns for {}", label)).size(17.0).family(semibold_family()));
                    ui.add_space(4.0);
                    ui.label(egui::RichText::new("One pattern per line, the same syntax as .stignore.").size(12.5).color(caption_color(dark)));
                    ui.add_space(12.0);
                    let edit = egui::TextEdit::multiline(text).desired_width(f32::INFINITY).desired_rows(8).font(egui::TextStyle::Monospace);
                    let edit_response = ui.add(edit);
                    access_label(ui.ctx(), edit_response.id, "Ignore patterns");
                    access_text_value(ui, edit_response.id, text);
                    ui.add_space(8.0);
                    ui.label(egui::RichText::new("Presets:").size(12.5).color(caption_color(dark)));
                    ui.horizontal_wrapped(|ui| {
                        for (preset, patterns) in [
                            ("Obsidian", vec![".obsidian/workspace*.json", ".obsidian/cache", ".trash"]),
                            ("Documents", vec![".DS_Store", "desktop.ini", "Thumbs.db"]),
                            ("Photos", vec!["*.aae", ".DS_Store"]),
                            ("Development", vec!["node_modules", ".git", "build", "dist", "DerivedData"]),
                        ] {
                            let chip = secondary_button(ui, preset);
                            access_label(ui.ctx(), chip.id, preset);
                            if chip.clicked() {
                                *preview = patterns.iter().map(|p| p.to_string()).collect();
                            }
                        }
                    });
                    if !preview.is_empty() {
                        ui.add_space(6.0);
                        ui.label(egui::RichText::new(format!("Will add: {}", preview.join(", "))).size(12.5).color(caption_color(dark)));
                        let apply = secondary_button(ui, "Apply preset");
                        access_label(ui.ctx(), apply.id, "Apply preset");
                        if apply.clicked() {
                            let mut lines: Vec<String> = text.lines().map(|l| l.to_string()).collect();
                            for pattern in preview.iter() {
                                if !lines.iter().any(|line| line == pattern) {
                                    lines.push(pattern.clone());
                                }
                            }
                            *text = lines.join("\n");
                            preview.clear();
                        }
                    }
                    ui.add_space(16.0);
                    ui.horizontal(|ui| {
                        if ui.button(egui::RichText::new("Cancel").size(14.0)).clicked() {
                            outcome = Some("cancel".to_string());
                        }
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let save = primary_button(ui, "Save");
                            access_label(ui.ctx(), save.id, "Save ignore patterns");
                            if save.clicked() {
                                outcome = Some(format!("save-ignores:{}", folder_id));
                            }
                        });
                    });
                });
            }
            Modal::Logs => {
                egui::Modal::new(egui::Id::new("modal-logs")).show(ctx, |ui| {
                    ui.set_max_width(560.0);
                    ui.set_min_width(500.0);
                    ui.label(egui::RichText::new("Syncthing logs").size(17.0).family(semibold_family()));
                    ui.add_space(12.0);
                    let filter_response = ui.add(
                        egui::TextEdit::singleline(&mut self.log_filter)
                            .desired_width(240.0)
                            .hint_text("Filter"),
                    );
                    access_label(ui.ctx(), filter_response.id, "Filter logs");
                    access_text_value(ui, filter_response.id, &mut self.log_filter);
                    ui.add_space(8.0);
                    let filter = self.log_filter.trim().to_lowercase();
                    let filtered: Vec<&str> = self
                        .log_lines
                        .iter()
                        .map(|l| l.as_str())
                        .filter(|l| filter.is_empty() || l.to_lowercase().contains(&filter))
                        .collect();
                    let row_count = filtered.len();
                    egui::ScrollArea::vertical().max_height(320.0).show_rows(ui, 16.0, row_count, |ui, range| {
                        for line in &filtered[range] {
                            ui.label(egui::RichText::new(*line).monospace().size(11.5));
                        }
                    });
                    if filtered.is_empty() {
                        ui.label(egui::RichText::new("No log lines match.").size(12.5).color(caption_color(dark)));
                    }
                    ui.add_space(16.0);
                    ui.horizontal(|ui| {
                        if ui.button(egui::RichText::new("Close").size(14.0)).clicked() {
                            outcome = Some("cancel".to_string());
                        }
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let copy = secondary_button(ui, "Copy logs");
                            access_label(ui.ctx(), copy.id, "Copy logs");
                            if copy.clicked() {
                                outcome = Some("copy-logs".to_string());
                            }
                        });
                    });
                });
            }
            Modal::Conflicts { folder_id, label } => {
                let fid = folder_id.clone();
                let files = self.conflict_files.get(&fid).cloned().unwrap_or_default();
                let folder_row = self.state.folders.iter().find(|row| row.id == fid).cloned();
                egui::Modal::new(egui::Id::new("modal-conflicts")).show(ctx, |ui| {
                    ui.set_max_width(620.0);
                    ui.set_min_width(460.0);
                    ui.label(egui::RichText::new(format!("Conflicts in {}", label)).size(17.0).family(semibold_family()));
                    ui.add_space(4.0);
                    ui.label(egui::RichText::new("Two devices changed the same file at once. Review both real versions, then choose which file keeps the original path.").size(12.5).color(caption_color(dark)));
                    ui.add_space(12.0);
                    if files.is_empty() {
                        ui.label(egui::RichText::new("No conflicts left in this folder.").size(14.0).color(caption_color(dark)));
                    } else {
                        egui::ScrollArea::vertical().max_height(420.0).show(ui, |ui| {
                            for (index, file) in files.iter().enumerate() {
                                let remote_ids = folder_row.as_ref().map(|row| row.shared_remote_ids.clone()).unwrap_or_default();
                                let copy_is_mine = roosync::status::conflict_copy_is_mine(&file.modifier_id, &self.state.my_id, &remote_ids, folder_row.as_ref().map(|row| row.folder_type.as_str()) == Some("sendreceive"), file.original_exists);
                                let original_label = match copy_is_mine {
                                    Some(true) => "Keep theirs",
                                    Some(false) => "Keep mine",
                                    None => "Keep original",
                                };
                                let copy_label = match copy_is_mine {
                                    Some(true) => "Keep mine",
                                    Some(false) => "Keep theirs",
                                    None => "Keep conflict copy",
                                };
                                ui.vertical(|ui| {
                                    ui.label(egui::RichText::new(&file.name).size(13.5).family(semibold_family()));
                                    ui.label(egui::RichText::new(home_relative(&file.path)).size(11.5).color(caption_color(dark)).monospace());
                                    ui.add_space(4.0);
                                    ui.horizontal_wrapped(|ui| {
                                        ui.label(egui::RichText::new(format!("Original: {}", roosync::status::format_bytes(file.original_size))).size(12.0).color(caption_color(dark)));
                                        ui.label(egui::RichText::new(format!("Conflict copy: {}", roosync::status::format_bytes(file.conflict_size))).size(12.0).color(caption_color(dark)));
                                    });
                                    if let Some(preview) = &file.original_preview {
                                        ui.label(egui::RichText::new(format!("Original preview: {}", preview)).size(12.0).color(caption_color(dark)));
                                    }
                                    if let Some(preview) = &file.conflict_preview {
                                        ui.label(egui::RichText::new(format!("Conflict copy preview: {}", preview)).size(12.0).color(caption_color(dark)));
                                    }
                                    let provenance = match copy_is_mine {
                                        Some(true) => "The other device kept the original name. Your edit is in the conflict copy.",
                                        Some(false) => "Your edit kept the original name. The other edit is in the conflict copy.",
                                        None => "Compare both files before choosing which one to keep.",
                                    };
                                    ui.label(egui::RichText::new(provenance).size(12.0).color(caption_color(dark)));
                                    ui.add_space(6.0);
                                    if self.state.cache_stale {
                                        ui.label(egui::RichText::new("Reconnect before resolving this conflict.").size(12.0).color(caption_color(dark)));
                                    } else {
                                        ui.horizontal_wrapped(|ui| {
                                            let original = secondary_button(ui, original_label);
                                            access_label(ui.ctx(), original.id, &format!("{} {}", original_label, file.name));
                                            if original.clicked() {
                                                outcome = Some(format!("conflict-original:{}", index));
                                            }
                                            let copy = secondary_button(ui, copy_label);
                                            access_label(ui.ctx(), copy.id, &format!("{} {}", copy_label, file.name));
                                            if copy.clicked() {
                                                outcome = Some(format!("conflict-copy:{}", index));
                                            }
                                            let both = secondary_button(ui, "Keep both");
                                            access_label(ui.ctx(), both.id, &format!("Keep both {}", file.name));
                                            if both.clicked() {
                                                outcome = Some(format!("conflict-both:{}", index));
                                            }
                                        });
                                    }
                                });
                                ui.add_space(10.0);
                                if index + 1 < files.len() {
                                    card_separator(ui);
                                }
                            }
                        });
                    }
                    ui.add_space(12.0);
                    ui.horizontal(|ui| {
                        if ui.button(egui::RichText::new("Close").size(14.0)).clicked() {
                            outcome = Some("cancel".to_string());
                        }
                    });
                });
            }
            Modal::Transfers { folder_id, label } => {
                let row = self.state.folders.iter().find(|row| row.id == *folder_id).cloned();
                egui::Modal::new(egui::Id::new("modal-transfers")).show(ctx, |ui| {
                    ui.set_max_width(620.0);
                    ui.set_min_width(460.0);
                    ui.label(egui::RichText::new(format!("Transfers in {}", label)).size(17.0).family(semibold_family()));
                    ui.add_space(8.0);
                    if let Some(row) = row {
                        let now = roosync::status::now_seconds();
                        let stale = transfer_stale_now(&row, now);
                        if let Some(snapshot) = row.transfer.clone() {
                            if stale {
                                ui.label(egui::RichText::new(snapshot.stale_reason.clone().unwrap_or_else(|| "Transfer state is stale.".into())).size(12.5).color(caption_color(dark)));
                                ui.add_space(6.0);
                            }
                            ui.horizontal(|ui| {
                                ui.label(egui::RichText::new("Pull order").size(14.0));
                                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                    let order_now = snapshot.transfer.order.clone();
                                    let orders = [
                                        ("random", "Random"),
                                        ("alphabetic", "Alphabetic"),
                                        ("smallestFirst", "Small files first"),
                                        ("largestFirst", "Largest first"),
                                        ("oldestFirst", "Oldest first"),
                                        ("newestFirst", "Newest first"),
                                    ];
                                    let current = orders.iter().find(|(value, _)| *value == order_now).map(|(_, name)| *name).unwrap_or(order_now.as_str());
                                    egui::ComboBox::from_id_salt(format!("transfer-order-{}", row.id))
                                        .selected_text(current)
                                        .show_ui(ui, |ui| {
                                            for (value, name) in orders {
                                                if ui.add_enabled(!stale, egui::SelectableLabel::new(order_now == value, name)).clicked() {
                                                    ui.memory_mut(|mem| mem.close_popup());
                                                    outcome = Some(format!("transfer-order:{}", value));
                                                }
                                            }
                                        });
                                    let small = secondary_button(ui, "Small files first");
                                    access_label(ui.ctx(), small.id, "Small files first");
                                    if small.clicked() && !stale {
                                        outcome = Some("transfer-order:smallestFirst".to_string());
                                    }
                                });
                            });
                            ui.add_space(4.0);
                            ui.horizontal(|ui| {
                                ui.label(egui::RichText::new("Data saver").size(14.0));
                                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                    let response = switch_widget(ui, snapshot.transfer.data_saver, "Data saver");
                                    if response.clicked() && !stale {
                                        outcome = Some(format!("transfer-saver:{}", !snapshot.transfer.data_saver));
                                    }
                                });
                            });
                            if snapshot.transfer.metered {
                                ui.label(egui::RichText::new("This network is metered. Files over 10 MB wait when Data saver is on.").size(12.0).color(caption_color(dark)));
                            }
                            ui.add_space(10.0);
                            let peer_lines = fresh_peer_lines(&row, now);
                            if !peer_lines.is_empty() {
                                section_header(ui, "Devices");
                                for line in &peer_lines {
                                    ui.label(egui::RichText::new(line).size(12.5));
                                }
                                ui.add_space(8.0);
                            }
                            section_header(ui, "Files");
                            if snapshot.transfer.files.is_empty() {
                                ui.label(egui::RichText::new("No incoming files are waiting.").size(12.5).color(caption_color(dark)));
                            } else {
                                egui::ScrollArea::vertical().max_height(260.0).show(ui, |ui| {
                                    for (index, file) in snapshot.transfer.files.iter().enumerate() {
                                        ui.horizontal(|ui| {
                                            ui.vertical(|ui| {
                                                ui.label(egui::RichText::new(&file.name).size(12.5));
                                                ui.label(egui::RichText::new(format!("{} · {}", file.state, roosync::status::format_bytes(file.size))).size(11.5).color(caption_color(dark)));
                                            });
                                            if file.state == "queued" && !stale {
                                                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                                    let button = secondary_button(ui, "Get this next");
                                                    access_label(ui.ctx(), button.id, &format!("Get this next {}", file.name));
                                                    if button.clicked() {
                                                        outcome = Some(format!("transfer-priority:{}", index));
                                                    }
                                                });
                                            }
                                        });
                                        ui.add_space(4.0);
                                    }
                                });
                                if snapshot.transfer.more {
                                    ui.label(egui::RichText::new("More files are waiting beyond this list.").size(11.5).color(caption_color(dark)));
                                }
                            }
                        } else {
                            ui.label(egui::RichText::new("Transfer state is not available yet.").size(13.0).color(caption_color(dark)));
                        }
                    }
                    ui.add_space(12.0);
                    if ui.button(egui::RichText::new("Close").size(14.0)).clicked() {
                        outcome = Some("cancel".to_string());
                    }
                });
            }
            Modal::Qr { url, invite, advanced } => {
                let need_build = self.qr_texture.as_ref().map(|(u, _)| u != url).unwrap_or(true);
                if need_build {
                    if let Ok(code) = qrcode::QrCode::new(url.as_bytes()) {
                        let width = code.width();
                        let quiet = 4usize;
                        let dim = width + quiet * 2;
                        let mut pixels = vec![egui::Color32::WHITE; dim * dim];
                        let colors = code.to_colors();
                        for y in 0..width {
                            for x in 0..width {
                                if colors[y * width + x] == qrcode::Color::Dark {
                                    pixels[(y + quiet) * dim + (x + quiet)] = egui::Color32::BLACK;
                                }
                            }
                        }
                        let image = egui::ColorImage { size: [dim, dim], pixels };
                        let tex = ctx.load_texture("roosync-qr", image, egui::TextureOptions::NEAREST);
                        self.qr_texture = Some((url.clone(), tex));
                    }
                }
                egui::Modal::new(egui::Id::new("modal-qr")).show(ctx, |ui| {
                    ui.set_max_width(420.0);
                    ui.set_min_width(340.0);
                    ui.label(egui::RichText::new("Show my QR code").size(17.0).family(semibold_family()));
                    ui.add_space(10.0);
                    if let Some((_, tex)) = &self.qr_texture {
                        let [dim, _] = tex.size();
                        let scale = (240.0 / dim as f32).floor().max(2.0);
                        let total = dim as f32 * scale;
                        ui.add(egui::Image::new((tex.id(), egui::vec2(total, total))));
                    }
                    ui.add_space(10.0);
                    ui.horizontal(|ui| {
                        let copy = secondary_button(ui, "Copy invite");
                        access_label(ui.ctx(), copy.id, "Copy invite");
                        if copy.clicked() {
                            outcome = Some("copy-qr".to_string());
                        }
                        if ui.button(egui::RichText::new("Cancel").size(14.0)).clicked() {
                            outcome = Some("cancel".to_string());
                        }
                    });
                    ui.add_space(6.0);
                    let advanced_button = ui.button(if *advanced { "Hide advanced" } else { "Advanced" });
                    access_label(ui.ctx(), advanced_button.id, "Advanced invite details");
                    if advanced_button.clicked() {
                        *advanced = !*advanced;
                    }
                    if *advanced {
                        ui.label(egui::RichText::new(format!("Device ID\n{}", invite.id)).size(11.5).monospace());
                        ui.label(egui::RichText::new(format!("Endpoint\n{}", invite.endpoint())).size(11.5).monospace().color(caption_color(dark)));
                        ui.label(egui::RichText::new(url.as_str()).size(10.5).monospace().color(caption_color(dark)));
                    }
                });
            }
            Modal::FirstRunShare { path } => {
                egui::Modal::new(egui::Id::new("modal-first-share")).show(ctx, |ui| {
                    ui.set_max_width(480.0);
                    ui.set_min_width(400.0);
                    ui.label(egui::RichText::new("Share this folder").size(17.0).family(semibold_family()));
                    ui.add_space(6.0);
                    ui.label(egui::RichText::new(home_relative(path)).size(12.5).monospace().color(caption_color(dark)));
                    ui.add_space(6.0);
                    ui.label(egui::RichText::new("After you explicitly share, edits and deletions move both ways with the recipient.").size(12.5).color(caption_color(dark)));
                    ui.add_space(12.0);
                    if self.state.rows.is_empty() {
                        ui.label(egui::RichText::new("No device is connected yet. Connect one first; this folder choice stays here.").size(13.0));
                        ui.add_space(8.0);
                        if ui.button(egui::RichText::new("Connect a device first").size(14.0)).clicked() {
                            outcome = Some("first-connect".to_string());
                        }
                    } else {
                        ui.label(egui::RichText::new("Choose recipient").size(13.0).family(semibold_family()));
                        for row in &self.state.rows {
                            let button = secondary_button(ui, &row.name);
                            access_label(ui.ctx(), button.id, &format!("Choose {}", row.name));
                            if button.clicked() {
                                outcome = Some(format!("first-recipient:{}", row.id));
                            }
                        }
                    }
                    ui.add_space(12.0);
                    if ui.button(egui::RichText::new("Cancel").size(14.0)).clicked() {
                        outcome = Some("first-cancel".to_string());
                    }
                });
            }
            Modal::None => {}
        }
        self.handle_modal_outcome(outcome);
    }

    fn handle_modal_outcome(&mut self, outcome: Option<String>) {
        if let Some(o) = outcome.clone() {
            if let Some(rest) = o.strip_prefix("speed:") {
                let mut parts = rest.split(':');
                let upload = parts.next() == Some("true");
                let value: i64 = parts.next().and_then(|v| v.parse().ok()).unwrap_or(0);
                self.modal = Modal::None;
                self.send(Command::SetSpeed { upload, kbps: value });
                return;
            }
            if o == "speed-custom" {
                if let Modal::Speed { custom, upload } = std::mem::replace(&mut self.modal, Modal::None) {
                    match custom.trim().parse::<i64>() {
                        Ok(v) if v >= 0 => self.send(Command::SetSpeed { upload, kbps: v }),
                        _ => {
                            self.state.status_line = "Enter a whole number of KB/s.".to_string();
                            self.modal = Modal::Speed { upload, custom };
                        }
                    }
                }
                return;
            }
        }
        if let Some(o) = outcome.clone() {
            if let Some(rest) = o.strip_prefix("save-ignores:") {
                let folder_id = rest.to_string();
                if let Modal::Ignores { text, .. } = std::mem::replace(&mut self.modal, Modal::None) {
                    self.send(Command::SaveIgnores { id: folder_id, text });
                }
                return;
            }
            if o == "copy-logs" {
                let filter = self.log_filter.trim().to_lowercase();
                let lines: Vec<String> = self
                    .log_lines
                    .iter()
                    .filter(|l| filter.is_empty() || l.to_lowercase().contains(&filter))
                    .cloned()
                    .collect();
                self.pending_copy = Some(lines.join("\n"));
                return;
            }
            for (prefix, choice) in [
                ("conflict-original:", roosync::status::ConflictChoice::Original),
                ("conflict-copy:", roosync::status::ConflictChoice::Copy),
                ("conflict-both:", roosync::status::ConflictChoice::Both),
            ] {
                if let Some(index) = o.strip_prefix(prefix).and_then(|v| v.parse::<usize>().ok()) {
                    if let Modal::Conflicts { folder_id, .. } = &self.modal {
                        let fid = folder_id.clone();
                        let folder_path = self
                            .state
                            .folders
                            .iter()
                            .find(|f| f.id == fid)
                            .map(|f| if f.resolved_path.is_empty() { f.path.clone() } else { f.resolved_path.clone() })
                            .unwrap_or_default();
                        if let Some(conflict) = self.conflict_files.get(&fid).and_then(|files| files.get(index)).cloned() {
                            self.send(Command::ResolveConflict {
                                folder_id: fid,
                                folder_path,
                                conflict,
                                choice,
                            });
                        }
                    }
                    return;
                }
            }
            if let Some(order) = o.strip_prefix("transfer-order:") {
                if let Modal::Transfers { folder_id, .. } = &self.modal {
                    self.send(Command::SetOrder { id: folder_id.clone(), order: order.to_string() });
                }
                return;
            }
            if let Some(enabled) = o.strip_prefix("transfer-saver:") {
                if let Modal::Transfers { folder_id, .. } = &self.modal {
                    self.send(Command::SetSaver { id: folder_id.clone(), enabled: enabled == "true" });
                }
                return;
            }
            if let Some(index) = o.strip_prefix("transfer-priority:").and_then(|v| v.parse::<usize>().ok()) {
                if let Modal::Transfers { folder_id, .. } = &self.modal {
                    let file = self
                        .state
                        .folders
                        .iter()
                        .find(|row| row.id == *folder_id)
                        .and_then(|row| row.transfer.as_ref())
                        .and_then(|snapshot| snapshot.transfer.files.get(index))
                        .map(|file| file.name.clone());
                    if let Some(file) = file {
                        self.send(Command::Prioritize { id: folder_id.clone(), file });
                    }
                }
                return;
            }
            if o == "copy-qr" {
                if let Modal::Qr { url, .. } = &self.modal {
                    self.pending_copy = Some(url.clone());
                    self.copied_at = Some(std::time::Instant::now());
                }
                return;
            }
            if let Some(canonical) = o.strip_prefix("first-recipient:") {
                let display = self
                    .state
                    .rows
                    .iter()
                    .find(|row| row.id == canonical)
                    .map(|row| row.name.clone())
                    .unwrap_or_else(|| canonical.chars().take(7).collect());
                self.modal = Modal::None;
                self.send(Command::LoadFolderRows { canonical: canonical.to_string(), display });
                return;
            }
            if o == "first-connect" {
                self.focus_paste_invite = true;
                self.modal = Modal::None;
                return;
            }
            if o == "first-cancel" {
                self.pending_first_share_path = None;
                self.modal = Modal::None;
                return;
            }
        }
        match outcome.as_deref() {
            Some("cancel") => {
                if matches!(self.modal, Modal::FirstRunShare { .. })
                    || (matches!(self.modal, Modal::Review { .. }) && self.pending_first_share_path.is_some())
                {
                    self.pending_first_share_path = None;
                }
                self.modal = Modal::None;
            }
            Some("pick-add") => {
                self.send(Command::PickFolder);
            }
            Some("add-path") => {
                let path = self.browse_buffer.trim().to_string();
                if path.is_empty() {
                    self.state.status_line = "Enter a folder path.".to_string();
                } else if let Modal::Browse { canonical, display } = std::mem::replace(&mut self.modal, Modal::None) {
                    self.add_share_path(&path);
                    self.browse_buffer.clear();
                    self.modal = Modal::ChooseFolders { canonical, display };
                }
            }
            Some("back-to-folders") => {
                if let Modal::Browse { canonical, display } = std::mem::replace(&mut self.modal, Modal::None) {
                    self.modal = Modal::ChooseFolders { canonical, display };
                }
            }
            Some("browse") => {
                if let Modal::ChooseFolders { canonical, display } = std::mem::replace(&mut self.modal, Modal::None) {
                    self.modal = Modal::Browse { canonical, display };
                }
            }
            Some("connect") => {
                if let Modal::Review { invite, .. } = std::mem::replace(&mut self.modal, Modal::None) {
                    self.send(Command::Connect(invite));
                }
            }
            Some("share-folders") => {
                if let Modal::ChooseFolders { canonical, display } = std::mem::replace(&mut self.modal, Modal::None) {
                    let chosen: Vec<(roosync::pair::FolderRow, String)> = self
                        .share_rows
                        .iter()
                        .filter(|r| r.checked && !r.row.shared)
                        .map(|r| (r.row.clone(), r.password.clone()))
                        .collect();
                    if chosen.is_empty() {
                        self.state.status_line = "No folders checked.".to_string();
                        self.modal = Modal::ChooseFolders { canonical, display };
                    } else {
                        self.send(Command::ShareFolders { canonical, display, chosen });
                    }
                }
            }
            Some("save-rename") => {
                match std::mem::replace(&mut self.modal, Modal::None) {
                    Modal::Rename { canonical, .. } => {
                        let name = self.rename_buffer.trim().to_string();
                        self.send(Command::Rename { canonical, name });
                    }
                    Modal::RenameSelf { .. } => {
                        let name = self.rename_buffer.trim().to_string();
                        self.send(Command::SetMyName(name));
                    }
                    _ => {}
                }
            }
            Some("save-hours") => {
                if let Modal::Hours { start, end } = std::mem::replace(&mut self.modal, Modal::None) {
                    let parsed_start = parse_hhmm(&start);
                    let parsed_end = parse_hhmm(&end);
                    match (parsed_start, parsed_end) {
                        (Some(s), Some(e)) => {
                            self.send(Command::SaveHours { start: s, end: e });
                        }
                        _ => {
                            self.state.status_line = "Enter times as HH:MM, for example 23:00.".to_string();
                            self.modal = Modal::Hours { start, end };
                        }
                    }
                }
            }
            _ => {}
        }
    }
}

fn access_label(ctx: &egui::Context, id: egui::Id, label: &str) {
    ctx.accesskit_node_builder(id, |node| {
        node.set_label(label.to_string());
    });
}

// Write AccessKit SetValue requests into the text field's state, the same as
// if the value had been typed. egui delivers the requests in the input events;
// nothing in egui applies them for plain text edits.
fn access_text_value(ui: &egui::Ui, id: egui::Id, target: &mut String) {
    let values: Vec<String> = ui.input(|input| {
        input
            .accesskit_action_requests(id, egui::accesskit::Action::SetValue)
            .filter_map(|request| match &request.data {
                Some(egui::accesskit::ActionData::Value(value)) => Some(value.to_string()),
                _ => None,
            })
            .collect()
    });
    if let Some(value) = values.into_iter().last() {
        *target = value;
    }
}

// Combos open and close through accessibility: advertise Expand and Collapse
// on the widget node and treat their requests like the click that toggles the popup.
fn chooser(ui: &mut egui::Ui, salt: &str, current: &str, access: &str, contents: impl FnOnce(&mut egui::Ui)) {
    #[cfg(target_os = "windows")]
    {
        let button = secondary_button(ui, current);
        ui.ctx().accesskit_node_builder(button.id, |node| {
            node.set_label(access.to_string());
            node.set_has_popup(egui::accesskit::HasPopup::Menu);
        });
        let popup_id = egui::Id::new(salt).with("popup");
        if button.clicked() {
            ui.memory_mut(|m| m.toggle_popup(popup_id));
        }
        egui::popup::popup_below_widget(ui, popup_id, &button, egui::popup::PopupCloseBehavior::CloseOnClick, contents);
    }
    #[cfg(not(target_os = "windows"))]
    {
        let combo = egui::ComboBox::from_id_salt(salt)
            .selected_text(egui::RichText::new(current).size(14.0))
            .show_ui(ui, contents);
        access_label(ui.ctx(), combo.response.id, access);
        access_combo(ui, &combo.response);
    }
}

#[cfg(not(target_os = "windows"))]
fn access_combo(ui: &egui::Ui, response: &egui::Response) {
    let popup_id = response.id.with("popup");
    let open = ui.memory(|mem| mem.is_popup_open(popup_id));
    ui.ctx().accesskit_node_builder(response.id, |node| {
        node.add_action(egui::accesskit::Action::Expand);
        node.add_action(egui::accesskit::Action::Collapse);
        node.set_expanded(open);
    });
    let expand = ui.input(|input| {
        input
            .has_accesskit_action_request(response.id, egui::accesskit::Action::Expand)
    });
    let collapse = ui.input(|input| {
        input
            .has_accesskit_action_request(response.id, egui::accesskit::Action::Collapse)
    });
    if expand {
        ui.memory_mut(|mem| mem.open_popup(popup_id));
    }
    if collapse {
        ui.memory_mut(|mem| mem.close_popup());
    }
}

fn parse_hhmm(raw: &str) -> Option<i64> {
    let trimmed = raw.trim();
    let (h, m) = trimmed.split_once(':')?;
    if h.len() > 2 || m.len() != 2 {
        return None;
    }
    let hour: i64 = h.parse().ok()?;
    let minute: i64 = m.parse().ok()?;
    if hour > 23 || minute > 59 {
        return None;
    }
    Some(hour * 60 + minute)
}

fn pick_folder_dialog() -> Option<String> {
    rfd::FileDialog::new()
        .set_title("Choose a folder to share")
        .pick_folder()
        .map(|p| p.to_string_lossy().to_string())
}
