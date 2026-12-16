#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]
use roosync::agent;
use roosync::pair;
use roosync::register;

fn usage() {
    eprintln!("roosync - RooSync Tailscale pairing companion\n\nUsage:\n  roosync                 open the RooSync window\n  roosync invite          print this device's pairing invite link\n  roosync open <url>      review a pairing invite, then connect on approval\n  roosync register        register the roosync:// link handler for this user\n  roosync agent           keep the RooSync engine running in the background
  roosync status          print the sync status of this device, its peers and folders");
}

fn fatal(err: String) -> ! {
    eprintln!("roosync: {}", err);
    std::process::exit(1)
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        if let Err(e) = ui_entry() {
            fatal(e);
        }
        return;
    }
    match args[0].as_str() {
        "invite" => {
            if args.len() != 1 {
                usage();
                std::process::exit(2);
            }
            match pair::generate_invite() {
                Ok(invite) => println!("{}", invite.url()),
                Err(e) => fatal(e),
            }
        }
        "open" => {
            if args.len() != 2 {
                usage();
                std::process::exit(2);
            }
            if let Err(e) = ui_open_invite(&args[1]) {
                fatal(e);
            }
        }
        "agent" => {
            if let Err(e) = agent::agent_loop() {
                fatal(e);
            }
        }
        "status" => {
            if args.len() != 1 {
                usage();
                std::process::exit(2);
            }
            if let Err(e) = print_status() {
                fatal(e);
            }
        }
        "register" => {
            if let Err(e) = register::register_url_handler() {
                fatal(e);
            }
            println!("roosync:// links now open with roosync for this user.");
        }
        "help" | "-h" | "--help" => usage(),
        _ => {
            usage();
            std::process::exit(2);
        }
    }
}

#[cfg(feature = "ui")]
fn ui_entry() -> Result<(), String> {
    ui::run_main_window(None)
}

#[cfg(not(feature = "ui"))]
fn ui_entry() -> Result<(), String> {
    eprintln!("roosync: this build has no window support; use the agent, invite, open and register commands");
    std::process::exit(1)
}

#[cfg(feature = "ui")]
fn ui_open_invite(url: &str) -> Result<(), String> {
    ui::run_main_window(Some(url.to_string()))
}

#[cfg(not(feature = "ui"))]
fn ui_open_invite(_url: &str) -> Result<(), String> {
    Err("this build has no window support".into())
}

fn print_status() -> Result<(), String> {
    let client = roosync::syncconfig::open_cached_syncthing()?;
    let snapshot = pair::fetch_snapshot(&client).map_err(|e| e.to_string())?;
    println!("Device: {}", snapshot.my_id);
    let mut connected_names = Vec::new();
    let conns = snapshot.connections.get("connections").cloned().unwrap_or(serde_json::Value::Null);
    let mut connected_count = 0;
    for device in &snapshot.devices {
        if device.device_id == snapshot.my_id {
            continue;
        }
        let entry = conns.get(&device.device_id);
        let is_connected = entry.and_then(|c| c.get("connected")).and_then(|v| v.as_bool()).unwrap_or(false);
        if is_connected {
            connected_count += 1;
            let name = if device.name.is_empty() { device.device_id.clone() } else { device.name.clone() };
            connected_names.push(name);
        }
    }
    println!("Peers: {} connected{}", connected_count, if connected_names.is_empty() { String::new() } else { format!(" ({})", connected_names.join(", ")) });
    for folder in &snapshot.folders {
        let label = if folder.label.is_empty() { &folder.id } else { &folder.label };
        let transfer_opt = folder.transfer.clone().or_else(|| roosync::transfers::fetch(&client, &folder.id).ok());
        if let Some(transfers) = transfer_opt {
            let row_connected: Vec<(String, bool)> = snapshot.devices.iter().map(|device| {
                let connected = conns.get(&device.device_id).and_then(|c| c.get("connected")).and_then(|v| v.as_bool()).unwrap_or(false);
                (device.device_id.clone(), connected)
            }).collect();
            for peer in &transfers.peers {
                if let Some(device) = snapshot.devices.iter().find(|d| d.device_id == peer.device_id) {
                    let name = if device.name.is_empty() { peer.device_id.clone() } else { device.name.clone() };
                    let connected = row_connected.iter().any(|(id, connected)| id == &peer.device_id && *connected);
                    let sequence_matches = folder.status.as_ref().map(|s| s.sequence == transfers.sequence).unwrap_or(false);
                    println!("  {}", roosync::transfers::fresh_peer_label(peer, &name, label, false, folder.paused, sequence_matches, connected));
                }
            }
        }
        match &folder.status {
            Some(status) => {
                let fs = roosync::status::FolderStatus {
                    state: status.state.clone(),
                    need_files: status.need_files,
                    need_bytes: status.need_bytes,
                    pull_errors: status.pull_errors,
                    state_changed: status.state_changed.clone(),
                    global_bytes: status.global_bytes,
                    in_sync_bytes: status.in_sync_bytes,
                    sequence: status.sequence,
                };
                let paused_note = if folder.paused { " (paused)" } else { "" };
                println!("Folder {}: {}{} — {}", label, fs.summary(), paused_note, folder.path);
            }
            None => println!("Folder {}: status unknown — {}", label, folder.path),
        }
    }
    if snapshot.folders.is_empty() {
        println!("Folders: none configured");
    }
    Ok(())
}

#[cfg(feature = "ui")]
mod ui;
