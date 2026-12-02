use std::path::PathBuf;
use std::process::Command;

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

fn systemd_reachable() -> bool {
    Command::new("systemctl")
        .args(["--user", "list-units"])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn unit_dir() -> Result<PathBuf, String> {
    Ok(config_home()?.join("systemd").join("user"))
}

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
