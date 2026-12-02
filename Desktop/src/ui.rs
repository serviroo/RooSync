use eframe::egui;
use serde::Deserialize;
use std::collections::HashMap;

pub fn run_main_window(invite: Option<String>) -> Result<(), String> {
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("RooSync")
            .with_inner_size([520.0, 640.0]),
        ..Default::default()
    };
    eframe::run_native(
        "RooSync",
        options,
        Box::new(move |_cc| Ok(Box::new(RoosyncApp::new(invite.clone())))),
    )
    .map_err(|e| format!("could not open the RooSync window: {}", e))
}

#[derive(Deserialize, Default, Clone)]
struct DeviceConfig {
    #[serde(rename = "deviceID", default)]
    device_id: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    addresses: Vec<String>,
}

#[derive(Deserialize, Default)]
struct Connections {
    #[serde(default)]
    connections: HashMap<String, ConnectionEntry>,
}

#[derive(Deserialize, Default)]
struct ConnectionEntry {
    #[serde(default)]
    connected: bool,
}

#[derive(Deserialize, Default)]
struct SystemStatusLite {
    #[serde(rename = "myID", default)]
    my_id: String,
}

struct DeviceRow {
    name: String,
    id: String,
    presence: String,
    paired: bool,
}

enum SetupState {
    Ready,
    EngineDown,
    StockEngine,
    TailscaleMissing,
    TailscaleSignIn(String),
    NoApi(String),
}

enum Modal {
    None,
    Hours {
        start: String,
        end: String,
    },
    Speed {
        upload: bool,
        custom: String,
    },
    Review {
        invite: roosync::invite::Invite,
        warning: String,
    },
    ChooseFolders {
        canonical: String,
        display: String,
    },
    Rename {
        canonical: String,
        original: String,
    },
}

struct FolderShareRow {
    row: roosync::pair::FolderRow,
    checked: bool,
    needs_password: bool,
    password: String,
}

struct RoosyncApp {
    invite: Option<String>,
    modal: Modal,
    paste_buffer: String,
    rename_buffer: String,
    share_rows: Vec<FolderShareRow>,
    share_message: String,
    unshared_devices: Vec<(String, String)>,
    rows: Vec<DeviceRow>,
    tailscale_peers: Vec<(String, bool)>,
    setup: SetupState,
    status_line: String,
    agent_registered: bool,
    last_refresh: std::time::Instant,
    screen: Screen,
    settings: roosync::settings::PersistedSettings,
}

#[derive(PartialEq, Clone, Copy)]
enum Screen {
    Devices,
    Folders,
    Settings,
}

impl RoosyncApp {
    fn new(invite: Option<String>) -> Self {
        let mut app = RoosyncApp {
            invite,
            modal: Modal::None,
            paste_buffer: String::new(),
            rename_buffer: String::new(),
            share_rows: Vec::new(),
            share_message: String::new(),
            unshared_devices: Vec::new(),
            rows: Vec::new(),
            tailscale_peers: Vec::new(),
            setup: SetupState::NoApi("loading".into()),
            status_line: String::new(),
            agent_registered: false,
            last_refresh: std::time::Instant::now() - std::time::Duration::from_secs(60),
            screen: Screen::Devices,
            settings: roosync::settings::load_settings().unwrap_or_default(),
        };
        app.refresh();
        app
    }

    fn refresh(&mut self) {
        self.last_refresh = std::time::Instant::now();
        self.rows.clear();
        self.tailscale_peers.clear();
        self.agent_registered = roosync::register::agent_registered();
        let client = match roosync::syncconfig::open_local_syncthing() {
            Ok(c) => c,
            Err(e) => {
                self.setup = SetupState::EngineDown;
                self.status_line = e;
                return;
            }
        };
        if !roosync::syncconfig::rest_reachable_now(&client) {
            self.setup = SetupState::EngineDown;
            self.status_line = "the sync engine is not running".into();
            return;
        }
        if let Err(e) = roosync::syncconfig::require_roosync(&client) {
            self.setup = SetupState::StockEngine;
            self.status_line = e;
            return;
        }
        match roosync::tailscale::tailscale_state() {
            Err(e) if roosync::tailscale::tailscale_missing(&e) => {
                self.setup = SetupState::TailscaleMissing;
                self.status_line = e;
                return;
            }
            Err(e) => {
                self.status_line = e;
            }
            Ok(status) => {
                if status.backend_state != "Running" {
                    self.setup = SetupState::TailscaleSignIn(status.backend_state.clone());
                } else {
                    self.setup = SetupState::Ready;
                }
                for peer in status.peers.values() {
                    let name = if peer.host_name.is_empty() { peer.dns_name.trim_end_matches('.').to_string() } else { peer.host_name.clone() };
                    self.tailscale_peers.push((name, peer.online));
                }
                self.tailscale_peers.sort();
            }
        }
        let devices_data = match client.do_request("GET", "/rest/config/devices", None) {
            Ok(d) => d,
            Err(_) => return,
        };
        let devices: Vec<DeviceConfig> = serde_json::from_slice(&devices_data).unwrap_or_default();
        let connections: Connections = client
            .do_request("GET", "/rest/system/connections", None)
            .ok()
            .and_then(|d| serde_json::from_slice(&d).ok())
            .unwrap_or_default();
        let stats: HashMap<String, serde_json::Value> = client
            .do_request("GET", "/rest/stats/device", None)
            .ok()
            .and_then(|d| serde_json::from_slice(&d).ok())
            .unwrap_or_default();
        let my_id = client
            .do_request("GET", "/rest/system/status", None)
            .ok()
            .and_then(|d| serde_json::from_slice::<SystemStatusLite>(&d).ok())
            .map(|s| s.my_id)
            .unwrap_or_default();
        for device in devices {
            if device.device_id == my_id {
                continue;
            }
            let canonical = roosync::policy::canonical_of(&device.device_id);
            if canonical.is_empty() {
                continue;
            }
            let connected = connections
                .connections
                .get(&device.device_id)
                .map(|c| c.connected)
                .unwrap_or(false);
            let presence = if connected {
                "Connected".to_string()
            } else {
                let last_seen = stats
                    .get(&device.device_id)
                    .and_then(|v| v.get("lastSeen"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                presence_text(last_seen)
            };
            let short_id: String = canonical.chars().filter(|c| *c != '-').take(14).collect();
            let name = if device.name.is_empty() { short_id } else { device.name.clone() };
            self.rows.push(DeviceRow {
                name,
                id: canonical,
                presence,
                paired: true,
            });
        }
        self.unshared_devices.clear();
        if let Ok(folders) = roosync::pair::list_folders(&client) {
            for row in &self.rows {
                let shared_any = folders.iter().any(|f| {
                    f.devices.iter().any(|d| roosync::pair::canonical_of(d) == row.id)
                });
                if !shared_any {
                    self.unshared_devices.push((row.id.clone(), row.name.clone()));
                }
            }
        }
    }

    fn open_review(&mut self, invite: roosync::invite::Invite) {
        let client = match roosync::syncconfig::open_local_syncthing() {
            Ok(c) => c,
            Err(e) => {
                self.status_line = e;
                return;
            }
        };
        if let Err(e) = roosync::pair::refuse_self_invite(&client, &invite) {
            self.status_line = e;
            return;
        }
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
        self.modal = Modal::Review { invite, warning };
    }

    fn open_choose_folders(&mut self, canonical: String, display: String) {
        let client = match roosync::syncconfig::open_local_syncthing() {
            Ok(c) => c,
            Err(e) => {
                self.status_line = e;
                return;
            }
        };
        let folders = match roosync::pair::list_folders(&client) {
            Ok(f) => f,
            Err(e) => {
                self.status_line = e;
                return;
            }
        };
        let rows = roosync::pair::folder_rows(&folders, &canonical);
        let device = roosync::pair::get_device_config(&client, &canonical).ok();
        let untrusted = device.map(|d| d.untrusted).unwrap_or(false);
        let chosen_probe: Vec<roosync::pair::FolderRow> = rows.iter().filter(|r| !r.shared).cloned().collect();
        let needing = roosync::pair::folders_needing_passwords(&client, &chosen_probe).unwrap_or_default();
        self.share_rows = rows
            .into_iter()
            .map(|r| FolderShareRow {
                needs_password: untrusted && needing.contains(&r.key),
                row: r,
                checked: false,
                password: String::new(),
            })
            .collect();
        self.share_message.clear();
        self.modal = Modal::ChooseFolders { canonical, display };
    }
}

fn presence_text(last_seen: &str) -> String {
    if last_seen.is_empty() || last_seen.starts_with("1970-01-01") {
        return "Never connected".into();
    }
    if let Ok(secs) = parse_rfc3339_seconds(last_seen) {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs() as i64;
        let delta = now - secs;
        if delta < 45 {
            return "Connected".into();
        }
        if delta < 90 {
            return "Last seen just now".into();
        }
        let minutes = delta / 60;
        if minutes < 90 {
            return format!("Last seen {} minutes ago", minutes);
        }
        let hours = minutes / 60;
        if hours < 48 {
            return format!("Last seen {} hours ago", hours);
        }
        let days = hours / 24;
        return format!("Last seen {} days ago", days);
    }
    "Never connected".into()
}

fn parse_rfc3339_seconds(raw: &str) -> Result<i64, ()> {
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

impl eframe::App for RoosyncApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        if self.last_refresh.elapsed() > std::time::Duration::from_secs(15) {
            self.refresh();
        }
        ctx.request_repaint_after(std::time::Duration::from_secs(5));
        egui::TopBottomPanel::top("tabs").show(ctx, |ui| {
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.add_space(8.0);
                ui.heading("RooSync");
                ui.separator();
                if ui.selectable_label(self.screen == Screen::Devices, "Devices").clicked() {
                    self.screen = Screen::Devices;
                }
                if ui.selectable_label(self.screen == Screen::Folders, "Folders").clicked() {
                    self.screen = Screen::Folders;
                }
                if ui.selectable_label(self.screen == Screen::Settings, "Settings").clicked() {
                    self.screen = Screen::Settings;
                }
            });
            ui.add_space(4.0);
        });
        egui::CentralPanel::default().show(ctx, |ui| {
            ui.add_space(8.0);
            if !matches!(self.modal, Modal::None) {
                self.modal_screen(ui);
                return;
            }
            match self.screen {
                Screen::Devices => self.devices_screen(ui),
                Screen::Folders => self.folders_screen(ui),
                Screen::Settings => self.settings_screen(ui),
            }
        });
    }
}

impl RoosyncApp {
    fn devices_screen(&mut self, ui: &mut egui::Ui) {
        match &self.setup {
            SetupState::EngineDown => {
                ui.label("Sync is not running on this computer.");
                if ui.button("Start sync").clicked() {
                    self.status_line = roosync::engine::ensure_engine_running().err().unwrap_or_default();
                    self.refresh();
                }
            }
            SetupState::StockEngine => {
                ui.label("This profile runs a stock syncthing without the RooSync extension.");
                ui.label("Switching shuts the running syncthing down through its own API and starts the RooSync engine on the same profile. Your configuration, devices and folders stay exactly as they are.");
                if ui.button("Switch this profile to RooSync").clicked() {
                    if let Ok(client) = roosync::syncconfig::open_local_syncthing() {
                        let config_path = roosync::syncconfig::syncthing_config_path().unwrap_or_default();
                        let home = std::path::Path::new(&config_path).parent().map(|p| p.to_string_lossy().to_string()).unwrap_or_default();
                        let _ = roosync::engine::shutdown_via_rest(&client);
                        if let Ok(config) = roosync::syncconfig::load_local_gui_config() {
                            roosync::engine::wait_for_port_free(&config, 30);
                        }
                        let _ = roosync::engine::start_engine(&home);
                        self.refresh();
                    }
                }
            }
            SetupState::TailscaleMissing => {
                ui.label("Tailscale is not installed. RooSync pairs devices over your tailnet.");
                if ui.button("Install Tailscale").clicked() {
                    let _ = roosync::tailscale::open_url(roosync::tailscale::tailscale_download_url());
                }
            }
            SetupState::TailscaleSignIn(state) => {
                ui.label(format!("Tailscale is installed but not connected ({}).", state));
                if ui.button("Sign in to Tailscale").clicked() {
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
                }
            }
            SetupState::NoApi(detail) => {
                ui.label(format!("The sync engine is not answering yet: {}", detail));
            }
            SetupState::Ready => {}
        }
        if !self.status_line.is_empty() && !matches!(self.setup, SetupState::Ready) {
            ui.add_space(4.0);
            ui.small(&self.status_line);
        }
        ui.add_space(8.0);
        ui.separator();
        ui.add_space(8.0);
        let mut actions = Vec::new();
        egui::ScrollArea::vertical().show(ui, |ui| {
            if !self.rows.is_empty() {
                ui.label(egui::RichText::new("Paired devices").strong());
                ui.add_space(4.0);
                for row in &self.rows {
                    ui.horizontal(|ui| {
                        ui.label(egui::RichText::new(&row.name).size(13.0));
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            ui.label(egui::RichText::new(&row.presence).size(13.0).weak());
                            if ui.small_button("Rename").clicked() {
                                actions.push(format!("rename:{}", row.id));
                            }
                            if ui.small_button("Folders").clicked() {
                                actions.push(format!("folders:{}", row.id));
                            }
                        });
                    });
                    ui.add_space(4.0);
                }
                ui.add_space(8.0);
            }
            if !self.tailscale_peers.is_empty() {
                ui.label(egui::RichText::new("On your tailnet").strong());
                ui.add_space(4.0);
                for (name, online) in &self.tailscale_peers {
                    let already = self.rows.iter().any(|r| !r.name.is_empty() && &r.name == name);
                    ui.horizontal(|ui| {
                        ui.label(egui::RichText::new(name).size(13.0));
                        if !online {
                            ui.label(egui::RichText::new("offline").size(13.0).weak());
                        }
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            if !already && ui.small_button("Connect").clicked() {
                                actions.push(format!("connect:{}", name));
                            }
                        });
                    });
                    ui.add_space(4.0);
                }
                ui.add_space(8.0);
            }
            if self.rows.is_empty() && self.tailscale_peers.is_empty() && matches!(self.setup, SetupState::Ready) {
                ui.label("No devices yet. Share an invite with another device, or paste its invite link.");
            }
        });
        if !self.unshared_devices.is_empty() && matches!(self.setup, SetupState::Ready) {
            ui.add_space(4.0);
            ui.label(egui::RichText::new("These devices have no shared folders yet").weak());
            let unshared: Vec<(String, String)> = self.unshared_devices.clone();
            for (id, name) in unshared {
                ui.horizontal(|ui| {
                    ui.label(egui::RichText::new(&name).size(13.0));
                    if ui.small_button("Choose folders").clicked() {
                        actions.push(format!("folders:{}", id));
                    }
                });
            }
            ui.add_space(4.0);
        }
        ui.separator();
        ui.horizontal(|ui| {
            if ui.button("Share invite").clicked() {
                actions.push("share".to_string());
            }
        });
        ui.add_space(4.0);
        ui.horizontal(|ui| {
            ui.label("Paste invite");
            let response = ui.add(egui::TextEdit::singleline(&mut self.paste_buffer).desired_width(220.0));
            response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::TextEdit, true, "Paste invite link"));
            if ui.button("Review").clicked() && !self.paste_buffer.trim().is_empty() {
                actions.push("review-paste".to_string());
            }
        });
        for action in actions {
            if action == "share" {
                match roosync::pair::generate_invite() {
                    Ok(invite) => {
                        let url = invite.url();
                        ui.ctx().copy_text(url.clone());
                        self.status_line = format!("Invite copied: {}", url);
                    }
                    Err(e) => self.status_line = e,
                }
            } else if action == "review-paste" {
                match roosync::invite::parse_invite(self.paste_buffer.trim()) {
                    Ok(invite) => {
                        self.paste_buffer.clear();
                        self.open_review(invite);
                    }
                    Err(e) => self.status_line = format!("This is not a valid RooSync pairing invite: {}", e),
                }
            } else if let Some(id) = action.strip_prefix("folders:") {
                let name = self.rows.iter().find(|r| r.id == id).map(|r| r.name.clone()).unwrap_or_else(|| id.to_string());
                self.open_choose_folders(id.to_string(), name);
            } else if let Some(name) = action.strip_prefix("connect:") {
                self.status_line = format!("Looking up {} on the tailnet", name);
                let client = roosync::syncconfig::open_local_syncthing().ok();
                if let Some(client) = client {
                    match roosync::tailscale::tailscale_state() {
                        Ok(status) => {
                            let peer = status.peers.values().find(|p| {
                                let n = if p.host_name.is_empty() { p.dns_name.trim_end_matches('.').to_string() } else { p.host_name.clone() };
                                n == name
                            });
                            if let Some(peer) = peer {
                                {
                                        let ips: Vec<std::net::IpAddr> = peer.tailscale_ips.iter().filter_map(|s| s.parse().ok()).collect();
                                        match roosync::pair::resolve_tailnet_identity(&client, &ips, 22000, true) {
                                        Ok(invite) => self.open_review(invite),
                                        Err(e) => self.status_line = e,
                                        }
                                    }
                            }
                        }
                        Err(e) => self.status_line = e,
                    }
                }
            } else if let Some(id) = action.strip_prefix("rename:") {
                if let Some(row) = self.rows.iter().find(|r| r.id == id) {
                    self.rename_buffer = row.name.clone();
                    self.modal = Modal::Rename { canonical: id.to_string(), original: row.name.clone() };
                }
            }
        }
    }

    fn modal_screen(&mut self, ui: &mut egui::Ui) {
        let mut outcome: Option<String> = None;
        match &mut self.modal {
            Modal::Review { invite, warning } => {
                ui.label(egui::RichText::new("Connect with this device?").strong());
                ui.add_space(8.0);
                ui.label("Syncthing ID:");
                ui.label(egui::RichText::new(&invite.id).monospace().size(13.0));
                ui.add_space(4.0);
                ui.label(format!("Fingerprint: {}", invite.fingerprint()));
                ui.add_space(4.0);
                ui.label(format!("Tailnet endpoint: {}", invite.endpoint()));
                ui.add_space(8.0);
                ui.label("Only continue if you expected this exact invite. The other device still has to approve this one, and folders are shared explicitly.");
                if !warning.is_empty() {
                    ui.add_space(4.0);
                    ui.label(egui::RichText::new(warning.as_str()).weak());
                }
                ui.add_space(8.0);
                ui.horizontal(|ui| {
                    if ui.button("Connect").clicked() {
                        outcome = Some("connect".to_string());
                    }
                    if ui.button("Cancel").clicked() {
                        outcome = Some("cancel".to_string());
                    }
                });
            }
            Modal::ChooseFolders { canonical: _, display } => {
                ui.label(egui::RichText::new(format!("Which folders should {} get?", display)).strong());
                ui.add_space(4.0);
                ui.label("Check folders to share, then Share.");
                ui.add_space(8.0);
                let already: Vec<String> = self.share_rows.iter().filter(|r| r.row.shared).map(|r| r.row.row.clone()).collect();
                let mut idx = 0;
                let count = self.share_rows.len();
                while idx < count {
                    if self.share_rows[idx].row.shared {
                        idx += 1;
                        continue;
                    }
                    ui.horizontal(|ui| {
                        let mut checked = self.share_rows[idx].checked;
                        if ui.checkbox(&mut checked, &self.share_rows[idx].row.row).changed() {
                            self.share_rows[idx].checked = checked;
                        }
                    });
                    if self.share_rows[idx].needs_password && self.share_rows[idx].checked {
                        ui.horizontal(|ui| {
                            ui.add_space(20.0);
                            ui.label("Folder password");
                            let edit = egui::TextEdit::singleline(&mut self.share_rows[idx].password).password(true).desired_width(180.0);
                            ui.add(edit);
                        });
                    }
                    idx += 1;
                }
                if !already.is_empty() {
                    ui.add_space(8.0);
                    ui.label(egui::RichText::new(format!("Already shared: {}", already.join("; "))).weak());
                }
                if !self.share_message.is_empty() {
                    ui.add_space(4.0);
                    ui.small(&self.share_message);
                }
                ui.add_space(8.0);
                ui.horizontal(|ui| {
                    if ui.button("Share").clicked() {
                        outcome = Some("share-folders".to_string());
                    }
                    if ui.button("Not now").clicked() {
                        outcome = Some("cancel".to_string());
                    }
                });
            }
            Modal::Rename { canonical: _, original } => {
                ui.label(egui::RichText::new("Rename this device").strong());
                ui.add_space(8.0);
                let edit = egui::TextEdit::singleline(&mut self.rename_buffer).desired_width(240.0);
                ui.add(edit);
                ui.add_space(8.0);
                let unchanged = self.rename_buffer.trim().is_empty() || self.rename_buffer.trim() == original.trim();
                ui.horizontal(|ui| {
                    if ui.add_enabled(!unchanged, egui::Button::new("Save")).clicked() {
                        outcome = Some("save-rename".to_string());
                    }
                    if ui.button("Cancel").clicked() {
                        outcome = Some("cancel".to_string());
                    }
                });
                if unchanged {
                    ui.small("Enter a new name to save.");
                }
            }
            Modal::Hours { start, end } => {
                ui.label(egui::RichText::new("When to sync").strong());
                ui.add_space(8.0);
                ui.horizontal(|ui| {
                    ui.label("From (24-hour, for example 23:00)");
                    ui.add(egui::TextEdit::singleline(start).desired_width(60.0));
                });
                ui.horizontal(|ui| {
                    ui.label("Until");
                    ui.add(egui::TextEdit::singleline(end).desired_width(60.0));
                });
                ui.small("Start equal to end means all day. Windows may cross midnight.");
                ui.add_space(8.0);
                ui.horizontal(|ui| {
                    if ui.button("Save").clicked() {
                        outcome = Some("save-hours".to_string());
                    }
                    if ui.button("Cancel").clicked() {
                        outcome = Some("cancel".to_string());
                    }
                });
            }
            Modal::Speed { upload, custom } => {
                ui.label(egui::RichText::new(if *upload { "Upload speed" } else { "Download speed" }).strong());
                ui.add_space(8.0);
                for (label, value) in [("No limit", 0i64), ("Gentle, 1 MB/s", 1024), ("Balanced, 5 MB/s", 5120)] {
                    if ui.button(label).clicked() {
                        outcome = Some(format!("speed:{}:{}", upload, value));
                    }
                    ui.add_space(2.0);
                }
                ui.add_space(4.0);
                ui.horizontal(|ui| {
                    ui.label("Custom, KB/s");
                    ui.add(egui::TextEdit::singleline(custom).desired_width(80.0));
                    if ui.button("Set").clicked() {
                        outcome = Some(format!("speed-custom:{}", upload));
                    }
                });
                ui.add_space(8.0);
                if ui.button("Cancel").clicked() {
                    outcome = Some("cancel".to_string());
                }
            }
            Modal::None => {}
        }
        if let Some(o) = outcome.clone() {
            if let Some(rest) = o.strip_prefix("speed:") {
                let mut parts = rest.split(':');
                let upload = parts.next() == Some("true");
                let value: i64 = parts.next().and_then(|v| v.parse().ok()).unwrap_or(0);
                self.modal = Modal::None;
                self.set_speed(upload, value);
                return;
            }
            if let Some(upload) = o.strip_prefix("speed-custom:") {
                let is_upload = upload == "true";
                if let Modal::Speed { custom, .. } = std::mem::replace(&mut self.modal, Modal::None) {
                    match custom.trim().parse::<i64>() {
                        Ok(v) if v >= 0 => self.set_speed(is_upload, v),
                        _ => {
                            self.status_line = "Enter a whole number of KB/s.".to_string();
                            self.modal = Modal::Speed { upload: is_upload, custom };
                        }
                    }
                }
                return;
            }
        }
        match outcome.as_deref() {
            Some("cancel") => self.modal = Modal::None,
            Some("connect") => {
                if let Modal::Review { invite, .. } = std::mem::replace(&mut self.modal, Modal::None) {
                    if let Ok(client) = roosync::syncconfig::open_local_syncthing() {
                        match roosync::pair::apply_invite(&client, &invite, false, false) {
                            Ok(()) => {
                                let fingerprint = invite.fingerprint();
                                self.refresh();
                                self.open_choose_folders(invite.id.clone(), fingerprint);
                            }
                            Err(e) => self.status_line = e,
                        }
                    }
                }
            }
            Some("share-folders") => {
                if let Modal::ChooseFolders { canonical, display } = std::mem::replace(&mut self.modal, Modal::None) {
                    if let Ok(client) = roosync::syncconfig::open_local_syncthing() {
                        let chosen: Vec<roosync::pair::FolderRow> = self
                            .share_rows
                            .iter()
                            .filter(|r| r.checked && !r.row.shared)
                            .map(|r| r.row.clone())
                            .collect();
                        if chosen.is_empty() {
                            self.modal = Modal::ChooseFolders { canonical, display };
                            self.share_message = "No folders checked.".to_string();
                        } else {
                            let passwords: std::collections::HashMap<String, String> = self
                                .share_rows
                                .iter()
                                .filter(|r| r.checked)
                                .map(|r| (r.row.key.clone(), r.password.clone()))
                                .collect();
                            match roosync::pair::share_chosen_folders(&client, &canonical, &display, &chosen, &passwords) {
                                Ok(shared) => {
                                    self.status_line = format!("Shared {} folder(s) with {}.", shared.len(), display);
                                    self.refresh();
                                }
                                Err(e) => {
                                    self.status_line = e;
                                    self.open_choose_folders(canonical, display);
                                }
                            }
                        }
                    }
                }
            }
            Some("save-hours") => {
                if let Modal::Hours { start, end } = std::mem::replace(&mut self.modal, Modal::None) {
                    let parsed_start = parse_hhmm(&start);
                    let parsed_end = parse_hhmm(&end);
                    match (parsed_start, parsed_end) {
                        (Some(s), Some(e)) => {
                            if let Ok(settings) = roosync::mutate_and_apply(|st| {
                                st.window_start_minutes = s;
                                st.window_end_minutes = e;
                                st.schedule_enabled = true;
                            }) {
                                self.settings = settings;
                                self.status_line = "Sync hours saved.".to_string();
                            }
                        }
                        _ => {
                            self.status_line = "Enter times as HH:MM, for example 23:00.".to_string();
                            self.modal = Modal::Hours { start, end };
                        }
                    }
                }
            }
            Some("save-rename") => {
                if let Modal::Rename { canonical, .. } = std::mem::replace(&mut self.modal, Modal::None) {
                    if let Ok(client) = roosync::syncconfig::open_local_syncthing() {
                        let body = serde_json::json!({ "name": self.rename_buffer.trim() });
                        match client.do_request("PATCH", &roosync::pair::device_config_path(&canonical), Some(body.to_string().as_bytes())) {
                            Ok(_) => {
                                self.status_line = "Name saved.".to_string();
                                self.refresh();
                            }
                            Err(e) => self.status_line = e,
                        }
                    }
                }
            }
            _ => {}
        }
    }

    fn folders_screen(&mut self, ui: &mut egui::Ui) {
        ui.label(egui::RichText::new("Folder status").strong());
        ui.add_space(4.0);
        if let Ok(client) = roosync::syncconfig::open_local_syncthing() {
            if let Ok(data) = client.do_request("GET", "/rest/config/folders", None) {
                if let Ok(folders) = serde_json::from_slice::<Vec<serde_json::Value>>(&data) {
                    for folder in &folders {
                        let label = folder
                            .get("label")
                            .and_then(|v| v.as_str())
                            .filter(|s| !s.is_empty())
                            .or_else(|| folder.get("id").and_then(|v| v.as_str()))
                            .unwrap_or("folder")
                            .to_string();
                        let paused = folder.get("paused").and_then(|v| v.as_bool()).unwrap_or(false);
                        let caption = if paused {
                            let settings = roosync::settings::load_settings().unwrap_or_default();
                            let reason = roosync::settings::policy_pause_reason(&settings);
                            if reason.is_empty() { "Paused".to_string() } else { reason }
                        } else {
                            "Sharing".to_string()
                        };
                        ui.horizontal(|ui| {
                            ui.label(egui::RichText::new(label).size(13.0));
                            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                ui.label(egui::RichText::new(caption).size(13.0).weak());
                            });
                        });
                        ui.add_space(4.0);
                    }
                }
            }
        }
    }

    fn settings_screen(&mut self, ui: &mut egui::Ui) {
        ui.label(egui::RichText::new("Settings").strong());
        ui.add_space(8.0);
        let when = if self.settings.schedule_enabled {
            format!("During set hours, {} to {}", roosync::settings::clock12(self.settings.window_start_minutes), roosync::settings::clock12(self.settings.window_end_minutes))
        } else {
            "Anytime".to_string()
        };
        ui.horizontal(|ui| {
            ui.label("When to sync");
            ui.label(egui::RichText::new(when).weak());
        });
        ui.horizontal(|ui| {
            if ui.button(if self.settings.schedule_enabled { "Use anytime" } else { "Use set hours" }).clicked() {
                let enabled = !self.settings.schedule_enabled;
                if let Ok(settings) = roosync::mutate_and_apply(|s| s.schedule_enabled = enabled) {
                    self.settings = settings;
                }
            }
            if ui.button("Edit hours").clicked() {
                self.modal = Modal::Hours {
                    start: format!("{:02}:{:02}", self.settings.window_start_minutes / 60, self.settings.window_start_minutes % 60),
                    end: format!("{:02}:{:02}", self.settings.window_end_minutes / 60, self.settings.window_end_minutes % 60),
                };
            }
        });
        ui.add_space(8.0);
        for upload in [true, false] {
            let title = if upload { "Upload speed" } else { "Download speed" };
            ui.horizontal(|ui| {
                ui.label(title);
                if ui.button("Change").clicked() {
                    self.modal = Modal::Speed { upload, custom: String::new() };
                }
            });
            ui.add_space(4.0);
        }
        ui.add_space(4.0);
        if roosync::power::has_battery() {
            ui.horizontal(|ui| {
                ui.label("Wait until plugged in");
                let mut wait = self.settings.wait_for_power;
                if ui.checkbox(&mut wait, "").changed() {
                    if let Ok(settings) = roosync::settings::mutate_settings(|s| s.wait_for_power = wait) {
                        self.settings = settings;
                        self.apply_policy_now();
                    }
                }
            });
            ui.add_space(8.0);
        }
        ui.horizontal(|ui| {
            ui.label("Only sync on this network");
            let mut lan = self.settings.lan_only;
            if ui.checkbox(&mut lan, "").changed() {
                if let Ok(client) = roosync::syncconfig::open_local_syncthing() {
                    if let Err(e) = roosync::policy::apply_lan_restriction(&client, lan) {
                        self.status_line = e;
                    } else if let Ok(settings) = roosync::settings::load_settings() {
                        self.settings = settings;
                    }
                }
            }
        });
        ui.small("Devices outside this network become unreachable, including over Tailscale.");
        ui.add_space(8.0);
        ui.horizontal(|ui| {
            ui.label("Start at sign-in");
            let mut registered = self.agent_registered;
            if ui.checkbox(&mut registered, "").changed() {
                let result = if registered {
                    roosync::register::register_agent()
                } else {
                    roosync::register::unregister_agent()
                };
                if let Err(e) = result {
                    self.status_line = e;
                }
                self.agent_registered = roosync::register::agent_registered();
            }
        });
        ui.add_space(8.0);
        if ui.button("Advanced settings").clicked() {
            if let Ok(config) = roosync::syncconfig::load_local_gui_config() {
                let scheme = if config.tls { "https" } else { "http" };
                let hostport = config.address.trim_start_matches("unix://");
                let _ = roosync::tailscale::open_url(&format!("{}://{}", scheme, hostport));
            }
        }
        if !self.status_line.is_empty() {
            ui.add_space(8.0);
            ui.small(&self.status_line);
        }
    }

    fn apply_policy_now(&mut self) {
        if let Ok(client) = roosync::syncconfig::open_local_syncthing() {
            let _ = roosync::policy::apply_power_policy(&client);
        }
    }

    fn set_speed(&mut self, upload: bool, kbps: i64) {
        if let Ok(client) = roosync::syncconfig::open_local_syncthing() {
            let key = if upload { "maxSendKbps" } else { "maxRecvKbps" };
            let body = serde_json::json!({ key: kbps });
            match client.do_request("PATCH", "/rest/config/options", Some(body.to_string().as_bytes())) {
                Ok(_) => self.status_line = "Speed saved.".to_string(),
                Err(e) => self.status_line = e,
            }
        }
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
