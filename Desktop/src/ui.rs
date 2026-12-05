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
}

enum Command {
    Refresh,
    StartSync,
    SwitchProfile,
    SignInTailscale,
    InstallTailscale,
    GenerateInvite,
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
    LoadFolderStatus,
    OpenAdvanced,
    PickFolder,
    AllowFirewall,
}

enum Event {
    State(Box<UiState>),
    ReviewReady { invite: roosync::invite::Invite, warning: String },
    InviteCopied(String),
    FolderRows { canonical: String, display: String, rows: Vec<(roosync::pair::FolderRow, bool)> },
    FolderStatusLines(Vec<(String, String, String)>),
    Message(String),
    PickedFolder(String),
}

fn build_state() -> UiState {
    let mut state = UiState {
        settings: roosync::settings::load_settings().unwrap_or_default(),
        has_battery: roosync::power::has_battery(),
        ..Default::default()
    };
    state.agent_registered = roosync::register::agent_registered();
    let client = match roosync::syncconfig::open_local_syncthing() {
        Ok(c) => c,
        Err(e) => {
            state.setup = "down".into();
            state.status_line = e;
            return state;
        }
    };
    if !roosync::syncconfig::rest_reachable_now(&client) {
        state.setup = "down".into();
        state.status_line = "the sync engine is not running".into();
        return state;
    }
    if let Err(e) = roosync::syncconfig::require_roosync(&client) {
        state.setup = "stock".into();
        state.status_line = e;
        return state;
    }
    match roosync::tailscale::tailscale_state() {
        Err(e) if roosync::tailscale::tailscale_missing(&e) => {
            state.setup = "no-tailscale".into();
            state.status_line = e;
        }
        Err(e) => {
            state.status_line = e;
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
    let devices_data = match client.do_request("GET", "/rest/config/devices", None) {
        Ok(d) => d,
        Err(_) => return state,
    };
    let devices: Vec<serde_json::Value> = serde_json::from_slice(&devices_data).unwrap_or_default();
    let connections: HashMap<String, bool> = client
        .do_request("GET", "/rest/system/connections", None)
        .ok()
        .and_then(|d| serde_json::from_slice::<serde_json::Value>(&d).ok())
        .map(|v| {
            v.get("connections")
                .and_then(|c| c.as_object())
                .map(|obj| {
                    obj.iter()
                        .map(|(k, val)| (k.clone(), val.get("connected").and_then(|x| x.as_bool()).unwrap_or(false)))
                        .collect()
                })
                .unwrap_or_default()
        })
        .unwrap_or_default();
    let mut last_seen: HashMap<String, i64> = HashMap::new();
    if let Ok(d) = client.do_request("GET", "/rest/stats/device", None) {
        if let Ok(v) = serde_json::from_slice::<serde_json::Value>(&d) {
            if let Some(obj) = v.as_object() {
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
        }
    }
    let my_id = client
        .do_request("GET", "/rest/system/status", None)
        .ok()
        .and_then(|d| serde_json::from_slice::<serde_json::Value>(&d).ok())
        .and_then(|v| v.get("myID").and_then(|x| x.as_str()).map(String::from))
        .unwrap_or_default();
    state.my_id = my_id.clone();
    let now = roosync::status::now_seconds();
    for device in &devices {
        let id = device.get("deviceID").and_then(|v| v.as_str()).unwrap_or("");
        if id == my_id {
            state.my_name = device.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
            continue;
        }
        let canonical = roosync::pair::canonical_of(id);
        if canonical.is_empty() {
            continue;
        }
        let presence = roosync::status::device_presence(id, &connections, &last_seen, now);
        let short_id: String = canonical.chars().filter(|c| *c != '-').take(14).collect();
        let name = device.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
        state.rows.push(DeviceRow {
            name: if name.is_empty() { short_id } else { name },
            id: canonical,
            presence,
        });
    }
    if let Ok(folders) = roosync::pair::list_folders(&client) {
        for row in &state.rows {
            let shared_any = folders.iter().any(|f| {
                f.devices.iter().any(|d| roosync::pair::canonical_of(d) == row.id)
            });
            if !shared_any {
                state.unshared.push((row.id.clone(), row.name.clone()));
            }
        }
    }
    if let Ok(d) = client.do_request("GET", "/rest/config/options", None) {
        if let Ok(v) = serde_json::from_slice::<serde_json::Value>(&d) {
            state.send_kbps = v.get("maxSendKbps").and_then(|x| x.as_i64()).unwrap_or(0);
            state.recv_kbps = v.get("maxRecvKbps").and_then(|x| x.as_i64()).unwrap_or(0);
            state.local_announce = v.get("localAnnounceEnabled").and_then(|x| x.as_bool()).unwrap_or(false);
            state.relays = v.get("relaysEnabled").and_then(|x| x.as_bool()).unwrap_or(false);
        }
    }
    if let Ok(config) = roosync::syncconfig::load_local_gui_config() {
        state.gui_address = config.address.clone();
        state.gui_tls = config.tls;
    }
    if state.setup == "ready" {
        if let Ok(bin) = roosync::engine::engine_binary() {
            state.firewall_blocked = !roosync::firewall::engine_rule_exists(&bin);
        }
    }
    state
}

fn build_folder_status_lines() -> Vec<(String, String, String)> {
    let mut lines = Vec::new();
    let Ok(client) = roosync::syncconfig::open_local_syncthing() else { return lines };
    let Ok(folders) = roosync::pair::list_folders(&client) else { return lines };
    let connections: HashMap<String, bool> = client
        .do_request("GET", "/rest/system/connections", None)
        .ok()
        .and_then(|d| serde_json::from_slice::<serde_json::Value>(&d).ok())
        .map(|v| {
            v.get("connections")
                .and_then(|c| c.as_object())
                .map(|obj| {
                    obj.iter()
                        .map(|(k, val)| (k.clone(), val.get("connected").and_then(|x| x.as_bool()).unwrap_or(false)))
                        .collect()
                })
                .unwrap_or_default()
        })
        .unwrap_or_default();
    let mut devices: Vec<roosync::pair::DeviceConfig> = Vec::new();
    if let Ok(d) = client.do_request("GET", "/rest/config/devices", None) {
        if let Ok(values) = serde_json::from_slice::<Vec<serde_json::Value>>(&d) {
            for value in values {
                devices.push(roosync::pair::DeviceConfig {
                    device_id: value.get("deviceID").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                    name: value.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                    addresses: Vec::new(),
                    allowed_networks: Vec::new(),
                    untrusted: false,
                    raw: value,
                });
            }
        }
    }
    let my_id = client
        .do_request("GET", "/rest/system/status", None)
        .ok()
        .and_then(|d| serde_json::from_slice::<serde_json::Value>(&d).ok())
        .and_then(|v| v.get("myID").and_then(|x| x.as_str()).map(String::from))
        .unwrap_or_default();
    let settings = roosync::settings::load_settings().unwrap_or_default();
    let pause_reason = roosync::settings::policy_pause_reason(&settings);
    let now = roosync::status::now_seconds();
    for folder in &folders {
        let label = if folder.label.is_empty() { folder.id.clone() } else { folder.label.clone() };
        let status = roosync::status::fetch_folder_status(&client, &folder.id).unwrap_or_default();
        let paused = status.state == "paused";
        let detail = roosync::status::folder_detail(paused, folder, &status, &devices, &connections, &pause_reason, now, &my_id);
        lines.push((label, status.summary(), detail));
    }
    lines
}

fn open_review_checks(invite: &roosync::invite::Invite) -> Result<String, String> {
    let client = roosync::syncconfig::open_local_syncthing()?;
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
    let client = roosync::syncconfig::open_local_syncthing()?;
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

fn worker(rx: mpsc::Receiver<Command>, tx: mpsc::Sender<Event>, ctx: egui::Context) {
    let send = |tx: &mpsc::Sender<Event>, event: Event| {
        let _ = tx.send(event);
        ctx.request_repaint();
    };
    while let Ok(command) = rx.recv() {
        match command {
            Command::Refresh => {
                send(&tx, Event::State(Box::new(build_state())));
            }
            Command::StartSync => {
                let message = roosync::engine::ensure_engine_running().err().unwrap_or_default();
                let mut state = build_state();
                if !message.is_empty() && state.setup == "down" {
                    state.status_line = message;
                }
                send(&tx, Event::State(Box::new(state)));
            }
            Command::SwitchProfile => {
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
                let mut state = build_state();
                if !message.is_empty() {
                    state.status_line = message;
                }
                send(&tx, Event::State(Box::new(state)));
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
                send(&tx, Event::State(Box::new(build_state())));
            }
            Command::InstallTailscale => {
                let _ = roosync::tailscale::open_url(roosync::tailscale::tailscale_download_url());
                send(&tx, Event::Message("The Tailscale download page is open. This window updates when Tailscale is ready.".into()));
            }
            Command::AllowFirewall => {
                let outcome = roosync::engine::engine_binary()
                    .map_err(|e| e.to_string())
                    .and_then(|bin| roosync::firewall::request_allow_rule(&bin));
                send_state_with_settings(&tx, outcome.err());
            }
            Command::GenerateInvite => match roosync::pair::generate_invite() {
                Ok(invite) => send(&tx, Event::InviteCopied(invite.url())),
                Err(e) => send(&tx, Event::Message(e)),
            },
            Command::ReviewInvite(invite) => match open_review_checks(&invite) {
                Ok(warning) => send(&tx, Event::ReviewReady { invite, warning }),
                Err(e) => send(&tx, Event::Message(e)),
            },
            Command::ResolvePeer(name) => {
                let outcome = (|| -> Result<roosync::invite::Invite, String> {
                    let client = roosync::syncconfig::open_local_syncthing()?;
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
                match outcome {
                    Ok(invite) => match open_review_checks(&invite) {
                        Ok(warning) => send(&tx, Event::ReviewReady { invite, warning }),
                        Err(e) => send(&tx, Event::Message(e)),
                    },
                    Err(e) => send(&tx, Event::Message(e)),
                }
            }
            Command::Connect(invite) => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_local_syncthing()?;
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
                        send(&tx, Event::State(Box::new(build_state())));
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
                    let client = roosync::syncconfig::open_local_syncthing()?;
                    let rows: Vec<roosync::pair::FolderRow> = chosen.iter().map(|(r, _)| r.clone()).collect();
                    let passwords: HashMap<String, String> = chosen.iter().map(|(r, p)| (r.key.clone(), p.clone())).collect();
                    roosync::pair::share_chosen_folders(&client, &canonical, &display, &rows, &passwords)
                })();
                match outcome {
                    Ok(shared) => {
                        send(&tx, Event::Message(format!("Shared {} folder(s) with {}.", shared.len(), display)));
                        send(&tx, Event::State(Box::new(build_state())));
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
                    let client = roosync::syncconfig::open_local_syncthing()?;
                    let body = serde_json::json!({ "name": name });
                    client.do_request("PATCH", &roosync::pair::device_config_path(&canonical), Some(body.to_string().as_bytes()))?;
                    Ok(())
                })();
                let mut state = build_state();
                state.status_line = match outcome {
                    Ok(()) => "Name saved.".into(),
                    Err(e) => e,
                };
                send(&tx, Event::State(Box::new(state)));
            }
            Command::SetMyName(name) => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_local_syncthing()?;
                    let my_id = client
                        .do_request("GET", "/rest/system/status", None)
                        .ok()
                        .and_then(|d| serde_json::from_slice::<serde_json::Value>(&d).ok())
                        .and_then(|v| v.get("myID").and_then(|x| x.as_str()).map(String::from))
                        .unwrap_or_default();
                    let body = serde_json::json!({ "name": name });
                    client.do_request("PATCH", &roosync::pair::device_config_path(&my_id), Some(body.to_string().as_bytes()))?;
                    Ok(())
                })();
                let mut state = build_state();
                state.status_line = match outcome {
                    Ok(()) => "Name saved.".into(),
                    Err(e) => e,
                };
                send(&tx, Event::State(Box::new(state)));
            }
            Command::SetSpeed { upload, kbps } => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_local_syncthing()?;
                    let key = if upload { "maxSendKbps" } else { "maxRecvKbps" };
                    let body = serde_json::json!({ key: kbps });
                    client.do_request("PATCH", "/rest/config/options", Some(body.to_string().as_bytes()))?;
                    Ok(())
                })();
                let mut state = build_state();
                state.status_line = match outcome {
                    Ok(()) => "Speed saved.".into(),
                    Err(e) => e,
                };
                send(&tx, Event::State(Box::new(state)));
            }
            Command::ToggleSchedule(enabled) => {
                let result = roosync::mutate_and_apply(|s| s.schedule_enabled = enabled);
                send_state_with_settings(&tx, result.err());
            }
            Command::SaveHours { start, end } => {
                let result = roosync::mutate_and_apply(|s| {
                    s.window_start_minutes = start;
                    s.window_end_minutes = end;
                    s.schedule_enabled = true;
                });
                send_state_with_settings(&tx, result.err());
            }
            Command::TogglePower(on) => {
                let result = roosync::mutate_and_apply(|s| s.wait_for_power = on);
                send_state_with_settings(&tx, result.err());
            }
            Command::ToggleLan(on) => {
                let outcome = (|| -> Result<(), String> {
                    let client = roosync::syncconfig::open_local_syncthing()?;
                    roosync::policy::apply_lan_restriction(&client, on)
                })();
                send_state_with_settings(&tx, outcome.err());
            }
            Command::ToggleLocalAnnounce(on) => {
                let outcome = patch_options(&serde_json::json!({ "localAnnounceEnabled": on }));
                send_state_with_settings(&tx, outcome.err());
            }
            Command::ToggleRelays(on) => {
                let outcome = roosync::policy::with_lan_lock(|| {
                    if on && roosync::settings::load_settings()?.lan_only {
                        return Err("relays stay off while Only sync on this network is on".into());
                    }
                    patch_options(&serde_json::json!({ "relaysEnabled": on }))
                });
                send_state_with_settings(&tx, outcome.err());
            }
            Command::ToggleRegister(on) => {
                let result = if on {
                    roosync::register::register_agent()
                } else {
                    roosync::register::unregister_agent()
                };
                send_state_with_settings(&tx, result.err());
            }
            Command::RegisterLinks => {
                let outcome = roosync::register::register_url_handler()
                    .map(|_| "RooSync is registered to open invite links.".to_owned())
                    .unwrap_or_else(|e| e);
                send(&tx, Event::Message(outcome));
            }
            Command::LoadFolderStatus => {
                send(&tx, Event::FolderStatusLines(build_folder_status_lines()));
            }
            Command::OpenAdvanced => {
                if let Ok(config) = roosync::syncconfig::load_local_gui_config() {
                    let scheme = if config.tls { "https" } else { "http" };
                    let hostport = config.address.trim_start_matches("unix://");
                    let _ = roosync::tailscale::open_url(&format!("{}://{}", scheme, hostport));
                }
            }
            Command::PickFolder => {
                if let Some(path) = pick_folder_dialog() {
                    send(&tx, Event::PickedFolder(path));
                }
            }
        }
    }
}

fn patch_options(body: &serde_json::Value) -> Result<(), String> {
    let client = roosync::syncconfig::open_local_syncthing()?;
    client.do_request("PATCH", "/rest/config/options", Some(body.to_string().as_bytes()))?;
    Ok(())
}

fn send_state_with_settings(tx: &mpsc::Sender<Event>, err: Option<String>) {
    let mut state = build_state();
    if let Some(e) = err {
        state.status_line = e;
    }
    let _ = tx.send(Event::State(Box::new(state)));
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
    folder_lines: Vec<(String, String, String)>,
    folder_lines_loading: bool,
    copied_at: Option<std::time::Instant>,
    pending_copy: Option<String>,
    last_dark: Option<bool>,
}

impl RoosyncApp {
    fn new(invite: Option<String>, ctx: egui::Context) -> Self {
        let (cmd_tx, cmd_rx) = mpsc::channel::<Command>();
        let (event_tx, event_rx) = mpsc::channel::<Event>();
        std::thread::spawn(move || worker(cmd_rx, event_tx, ctx));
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
            folder_lines: Vec::new(),
            folder_lines_loading: false,
            copied_at: None,
            pending_copy: None,
            last_dark: None,
        };
        app.send(Command::Refresh);
        if let Some(raw) = invite {
            if let Ok(parsed) = roosync::invite::parse_invite(&raw) {
                app.send(Command::ReviewInvite(parsed));
            }
        }
        app
    }

    fn send(&mut self, command: Command) {
        if self.tx.send(command).is_ok() {
            self.waiting_since = Some(std::time::Instant::now());
        }
    }

    fn drain_events(&mut self) {
        while let Ok(event) = self.rx.try_recv() {
            match event {
                Event::State(state) => {
                    self.state = *state;
                    self.have_state = true;
                    self.waiting_since = None;
                }
                Event::ReviewReady { invite, warning } => {
                    self.modal = Modal::Review { invite, warning };
                }
                Event::InviteCopied(url) => {
                    self.pending_copy = Some(url);
                    self.copied_at = Some(std::time::Instant::now());
                }
                Event::FolderRows { canonical, display, rows } => {
                    self.share_rows = rows
                        .into_iter()
                        .map(|(r, needs)| ShareRow {
                            row: r,
                            needs_password: needs,
                            checked: false,
                            password: String::new(),
                        })
                        .collect();
                    self.modal = Modal::ChooseFolders { canonical, display };
                    self.waiting_since = None;
                }
                Event::FolderStatusLines(lines) => {
                    self.folder_lines = lines;
                    self.folder_lines_loading = false;
                }
                Event::Message(message) => {
                    self.state.status_line = message;
                    self.waiting_since = None;
                }
                Event::PickedFolder(path) => {
                    if !path.is_empty() {
                        if matches!(self.modal, Modal::ChooseFolders { .. }) {
                            self.add_share_path(&path);
                        } else {
                            self.browse_buffer = path;
                        }
                    }
                }
            }
        }
    }
}

impl eframe::App for RoosyncApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.drain_events();
        if let Some(text) = self.pending_copy.take() {
            ctx.copy_text(text);
        }
        let dark = ctx.style().visuals.dark_mode;
        if self.last_dark != Some(dark) {
            self.last_dark = Some(dark);
            apply_shell_style(ctx, dark);
        }
        if self.waiting_since.is_none() && self.last_refresh_sent.elapsed() > std::time::Duration::from_secs(15) {
            self.last_refresh_sent = std::time::Instant::now();
            self.send(Command::Refresh);
            if self.screen == Screen::Folders {
                let _ = self.tx.send(Command::LoadFolderStatus);
            }
        }
        if self.copied_at.map(|t| t.elapsed() < std::time::Duration::from_secs(3)).unwrap_or(false) {
            ctx.request_repaint_after(std::time::Duration::from_millis(300));
        }
        ctx.request_repaint_after(std::time::Duration::from_secs(2));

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

fn dots_button(ui: &mut egui::Ui, label: &str) -> egui::Response {
    let desired = egui::vec2(28.0, 24.0);
    let (rect, response) = ui.allocate_exact_size(desired, egui::Sense::click());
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
                    for (screen, label) in [(Screen::Devices, "Devices"), (Screen::Folders, "Folders"), (Screen::Settings, "Settings")] {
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
                            if screen == Screen::Folders {
                                self.folder_lines_loading = true;
                                let _ = self.tx.send(Command::LoadFolderStatus);
                            }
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
        if !self.state.status_line.is_empty() {
            ui.label(egui::RichText::new(&self.state.status_line.clone()).size(12.5).color(caption_color(dark)));
            ui.add_space(8.0);
        }
        if setup == "ready" && !self.state.rows.is_empty() {
            section_header(ui, "Your devices");
            let rows = self.state.rows.clone();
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
                            let presence_caption = if connected {
                                "Connected".to_string()
                            } else if row.presence.is_empty() {
                                "Never connected".to_string()
                            } else {
                                row.presence.clone()
                            };
                            ui.label(egui::RichText::new(presence_caption).size(12.5).color(caption_color(dark)));
                        });
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let dots = dots_button(ui, &format!("More actions for {}", row.name));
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
                    for (index, (name, online, address)) in peers.iter().enumerate() {
                        ui.add_space(4.0);
                        ui.horizontal(|ui| {
                            ui.set_min_height(36.0);
                            ui.vertical(|ui| {
                                ui.label(egui::RichText::new(name).size(14.0).family(semibold_family()));
                                let caption = if !online {
                                    "Offline".to_string()
                                } else if address.is_empty() {
                                    "On your tailnet".to_string()
                                } else {
                                    address.clone()
                                };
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
            if self.state.rows.is_empty() && self.state.peers.is_empty() {
                ui.add_space(8.0);
                ui.label(
                    egui::RichText::new("No devices yet. Share an invite with another device, or paste its invite link.")
                        .size(12.5)
                        .color(caption_color(dark)),
                );
            }
        }
        for command in actions {
            self.send(command);
        }
    }

    fn folders_screen(&mut self, ui: &mut egui::Ui) {
        let dark = ui.visuals().dark_mode;
        section_header(ui, "Folder status");
        if self.folder_lines_loading {
            card(ui, |ui| {
                ui.add_space(8.0);
                ui.label(egui::RichText::new("Loading folder status").size(14.0).color(caption_color(dark)));
                ui.add_space(8.0);
            });
            return;
        }
        if self.folder_lines.is_empty() {
            card(ui, |ui| {
                ui.add_space(8.0);
                ui.label(egui::RichText::new("No folders yet. Share a folder with a device and it shows up here.").size(14.0).color(caption_color(dark)));
                ui.add_space(8.0);
            });
            return;
        }
        let lines = self.folder_lines.clone();
        let count = lines.len();
        card(ui, |ui| {
            for (index, (label, summary, detail)) in lines.iter().enumerate() {
                ui.add_space(4.0);
                ui.horizontal(|ui| {
                    ui.set_min_height(36.0);
                    let failing = summary.contains("Couldn't") || detail.contains("Couldn't");
                    let synced = summary.starts_with("Synced");
                    let dot = if failing {
                        destructive_color(dark)
                    } else if synced {
                        dot_green(dark)
                    } else {
                        dot_grey()
                    };
                    status_dot(ui, dot);
                    ui.vertical(|ui| {
                        ui.horizontal(|ui| {
                            ui.label(egui::RichText::new(label).size(14.0).family(semibold_family()));
                            ui.label(egui::RichText::new(summary).size(12.5).color(caption_color(dark)));
                        });
                        if !detail.is_empty() {
                            ui.label(egui::RichText::new(detail).size(12.5).color(caption_color(dark)));
                        }
                    });
                });
                ui.add_space(4.0);
                if index + 1 < count {
                    card_separator(ui);
                }
            }
        });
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
        });
        if !self.state.status_line.is_empty() {
            ui.add_space(12.0);
            ui.label(egui::RichText::new(&self.state.status_line.clone()).size(12.5).color(caption_color(dark)));
        }
        for command in actions {
            self.send(command);
        }
    }
}

fn home_relative(path: &str) -> String {
    if let Some(home) = std::env::var_os("HOME") {
        let home = home.to_string_lossy().to_string();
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
        match outcome.as_deref() {
            Some("cancel") => self.modal = Modal::None,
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
