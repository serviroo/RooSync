use std::path::PathBuf;
use std::process::Command;

#[cfg(target_os = "linux")]
fn config_home() -> Result<PathBuf, String> {
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        if !xdg.is_empty() {
            return Ok(PathBuf::from(xdg));
        }
    }
    let home = dirs::home_dir().ok_or("no home directory")?;
    Ok(home.join(".config"))
}

fn data_home() -> Result<PathBuf, String> {
    if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
        if !xdg.is_empty() {
            return Ok(PathBuf::from(xdg));
        }
    }
    let home = dirs::home_dir().ok_or("no home directory")?;
    Ok(home.join(".local").join("share"))
}

fn exe_path() -> Result<String, String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let exe = exe.canonicalize().unwrap_or(exe);
    Ok(exe.to_string_lossy().to_string())
}

#[cfg(target_os = "linux")]
fn systemd_reachable() -> bool {
    Command::new("systemctl")
        .args(["--user", "list-units"])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

#[cfg(target_os = "linux")]
fn unit_dir() -> Result<PathBuf, String> {
    Ok(config_home()?.join("systemd").join("user"))
}

#[cfg(target_os = "linux")]
pub fn register_agent() -> Result<(), String> {
    let exe = exe_path()?;
    if systemd_reachable() {
        let dir = unit_dir()?;
        std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        let unit = format!(
            "[Unit]\nDescription=RooSync sync engine agent\n\n[Service]\nExecStart=\"{}\" agent\nRestart=on-failure\n\n[Install]\nWantedBy=default.target\n",
            exe
        );
        let path = dir.join("roosync-agent.service");
        std::fs::write(&path, unit).map_err(|e| e.to_string())?;
        run_systemctl(&["--user", "daemon-reload"])?;
        run_systemctl(&["--user", "enable", "--now", "roosync-agent.service"])?;
        return Ok(());
    }
    let dir = config_home()?.join("autostart");
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let escaped = exe.replace('%', "%%");
    let content = format!(
        "[Desktop Entry]\nType=Application\nName=RooSync Agent\nComment=Keeps the RooSync sync engine running\nExec=\"{}\" agent\nTerminal=false\nNoDisplay=true\nX-GNOME-Autostart-enabled=true\n",
        escaped
    );
    std::fs::write(dir.join("roosync-agent.desktop"), content).map_err(|e| e.to_string())
}

#[cfg(target_os = "linux")]
fn run_systemctl(args: &[&str]) -> Result<(), String> {
    let output = Command::new("systemctl").args(args).output().map_err(|e| e.to_string())?;
    if !output.status.success() {
        return Err(format!(
            "systemctl {} failed: {}",
            args.join(" "),
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(())
}

#[cfg(target_os = "linux")]
pub fn agent_registered() -> bool {
    if systemd_reachable() {
        if let Ok(dir) = unit_dir() {
            return dir.join("roosync-agent.service").exists();
        }
    }
    if let Ok(dir) = config_home() {
        return dir.join("autostart").join("roosync-agent.desktop").exists();
    }
    false
}

#[cfg(target_os = "linux")]
pub fn unregister_agent() -> Result<(), String> {
    let mut removed = false;
    if systemd_reachable() {
        if let Ok(dir) = unit_dir() {
            let path = dir.join("roosync-agent.service");
            if path.exists() {
                let _ = Command::new("systemctl")
                    .args(["--user", "disable", "--now", "roosync-agent.service"])
                    .output();
                std::fs::remove_file(&path).map_err(|e| e.to_string())?;
                let _ = Command::new("systemctl").args(["--user", "daemon-reload"]).output();
                removed = true;
            }
        }
    }
    if let Ok(dir) = config_home() {
        let path = dir.join("autostart").join("roosync-agent.desktop");
        if path.exists() {
            std::fs::remove_file(&path).map_err(|e| e.to_string())?;
            removed = true;
        }
    }
    if !removed {
        return Err("RooSync was not registered to start at sign-in".into());
    }
    Ok(())
}

pub fn register_url_handler() -> Result<(), String> {
    let exe = exe_path()?;
    let dir = data_home()?.join("applications");
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let escaped = exe.replace('%', "%%");
    let content = format!(
        "[Desktop Entry]\nType=Application\nName=RooSync Pairing\nComment=Open RooSync Tailscale pairing invites\nExec=\"{}\" open %u\nTerminal=false\nNoDisplay=true\nMimeType=x-scheme-handler/roosync;\n",
        escaped
    );
    let path = dir.join("roosync.desktop");
    if let Ok(existing) = std::fs::read_to_string(&path) {
        if existing != content {
            return Err(format!(
                "a different RooSync pairing handler already exists at {}; remove it yourself before registering this one",
                path.display()
            ));
        }
    }
    std::fs::write(&path, &content).map_err(|e| e.to_string())?;
    let current = Command::new("xdg-mime")
        .args(["query", "default", "x-scheme-handler/roosync"])
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .unwrap_or_default();
    if !current.is_empty() && current != "roosync.desktop" {
        return Err(format!(
            "roosync:// links already open with {} for this user; change the default yourself if you want this app instead",
            current
        ));
    }
    let output = Command::new("xdg-mime")
        .args(["default", "roosync.desktop", "x-scheme-handler/roosync"])
        .output()
        .map_err(|e| e.to_string())?;
    if !output.status.success() {
        return Err(format!(
            "xdg-mime could not register the handler: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(())
}

#[cfg(target_os = "linux")]
pub fn tailscale_login_url(binary: &str, args: &[&str]) -> Result<String, String> {
    let child = Command::new(binary)
        .args(args)
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn();
    let mut child = match child {
        Ok(c) => c,
        Err(e) => return Err(format!("tailscale {} failed: {}", args.join(" "), e)),
    };
    let start = std::time::Instant::now();
    let mut collected = String::new();
    loop {
        if start.elapsed() > std::time::Duration::from_secs(15) {
            let _ = child.kill();
            return Err(format!("tailscale {} printed no sign-in link before it was stopped", args.join(" ")));
        }
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) => {}
            Err(e) => return Err(e.to_string()),
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    let output = child.wait_with_output().map_err(|e| e.to_string())?;
    collected.push_str(&String::from_utf8_lossy(&output.stdout));
    collected.push_str(&String::from_utf8_lossy(&output.stderr));
    for field in collected.split_whitespace() {
        if field.starts_with("https://login.tailscale.com/") {
            return Ok(field.trim_end_matches(['.', ',', ')', ';']).to_string());
        }
    }
    Ok(String::new())
}

#[cfg(target_os = "windows")]
fn run_key() -> Result<winreg::RegKey, String> {
    winreg::RegKey::predef(winreg::enums::HKEY_CURRENT_USER)
        .open_subkey_with_flags("Software\\Microsoft\\Windows\\CurrentVersion\\Run", winreg::enums::KEY_ALL_ACCESS)
        .map_err(|e| format!("could not open the Run key: {}", e))
}

#[cfg(target_os = "windows")]
pub fn register_agent() -> Result<(), String> {
    let exe = exe_path()?;
    run_key()?
        .set_value("RooSync", &format!("\"{}\" agent", exe))
        .map_err(|e| format!("could not write the Run key: {}", e))
}

#[cfg(target_os = "windows")]
pub fn agent_registered() -> bool {
    run_key()
        .and_then(|key| key.get_value::<String, _>("RooSync").map_err(|e| e.to_string()))
        .map(|value| value.contains("roosync"))
        .unwrap_or(false)
}

#[cfg(target_os = "windows")]
pub fn unregister_agent() -> Result<(), String> {
    if !agent_registered() {
        return Err("RooSync was not registered to start at sign-in".into());
    }
    run_key()?
        .delete_value("RooSync")
        .map_err(|e| format!("could not remove the Run key value: {}", e))
}

#[cfg(target_os = "macos")]
fn launch_agent_path() -> Result<PathBuf, String> {
    let home = dirs::home_dir().ok_or("no home directory")?;
    Ok(home.join("Library").join("LaunchAgents").join("com.roosync.agent.plist"))
}

#[cfg(target_os = "macos")]
pub fn register_agent() -> Result<(), String> {
    let exe = exe_path()?;
    let path = launch_agent_path()?;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    let plist = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n<dict>\n\t<key>Label</key>\n\t<string>com.roosync.agent</string>\n\t<key>ProgramArguments</key>\n\t<array>\n\t\t<string>{}</string>\n\t\t<string>agent</string>\n\t</array>\n\t<key>RunAtLoad</key>\n\t<true/>\n</dict>\n</plist>\n",
        exe
    );
    std::fs::write(&path, plist).map_err(|e| e.to_string())?;
    let _ = Command::new("launchctl")
        .args(["bootstrap", &format!("gui/{}", unsafe { libc_getuid() }), &path.to_string_lossy()])
        .output();
    Ok(())
}

#[cfg(target_os = "macos")]
fn libc_getuid() -> u32 {
    let output = Command::new("id").args(["-u"]).output();
    output
        .ok()
        .and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse::<u32>().ok())
        .unwrap_or(501)
}

#[cfg(target_os = "macos")]
pub fn agent_registered() -> bool {
    launch_agent_path().map(|p| p.exists()).unwrap_or(false)
}

#[cfg(target_os = "macos")]
pub fn unregister_agent() -> Result<(), String> {
    let path = launch_agent_path()?;
    if !path.exists() {
        return Err("RooSync was not registered to start at sign-in".into());
    }
    let _ = Command::new("launchctl")
        .args(["bootout", &format!("gui/{}/com.roosync.agent", libc_getuid())])
        .output();
    std::fs::remove_file(&path).map_err(|e| e.to_string())
}
