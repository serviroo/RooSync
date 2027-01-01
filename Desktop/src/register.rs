#[cfg(any(target_os = "linux", target_os = "macos"))]
use std::path::PathBuf;
#[cfg(any(target_os = "linux", target_os = "macos"))]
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

#[cfg(target_os = "linux")]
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
    static REACHABLE: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *REACHABLE.get_or_init(|| {
        Command::new("systemctl")
            .args(["--user", "list-units"])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    })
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

#[cfg(target_os = "linux")]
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

#[cfg(target_os = "macos")]
pub fn register_url_handler() -> Result<(), String> {
    let exe = std::env::current_exe().and_then(std::fs::canonicalize).map_err(|e| e.to_string())?;
    let bundle = exe.ancestors().find(|p| p.extension() == Some(std::ffi::OsStr::new("app"))).ok_or("Install the RooSync app before registering invite links.")?;
    let output = Command::new("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister").arg("-f").arg(bundle).output().map_err(|e| e.to_string())?;
    if !output.status.success() {
        return Err(format!("Could not register RooSync invite links: {}", String::from_utf8_lossy(&output.stderr).trim()));
    }
    Ok(())
}

#[cfg(target_os = "windows")]
pub fn register_url_handler() -> Result<(), String> {
    let exe = crate::firewall::plain_path(&exe_path()?);
    let command = format!("\"{}\" open \"%1\"", exe);
    let hkcu = winreg::RegKey::predef(winreg::enums::HKEY_CURRENT_USER);
    match hkcu.open_subkey("Software\\Microsoft\\Windows\\Shell\\Associations\\UrlAssociations\\roosync\\UserChoice") {
        Ok(choice) => {
            let progid: String = choice
                .get_value("ProgId")
                .map_err(|e| format!("could not read the chosen roosync:// handler: {}", e))?;
            if !progid.eq_ignore_ascii_case("roosync") {
                return Err(format!(
                    "you chose {} to open roosync:// links; change that choice yourself before registering this one",
                    progid
                ));
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(format!("could not read the chosen roosync:// handler: {}", e)),
    }
    let hkcr = winreg::RegKey::predef(winreg::enums::HKEY_CLASSES_ROOT);
    match hkcr.open_subkey("roosync") {
        Ok(class) => {
            let existing: String = class
                .open_subkey("shell\\open\\command")
                .and_then(|cmd| cmd.get_value(""))
                .map_err(|e| format!("an incomplete roosync:// handler is already registered; remove it yourself before registering this one ({})", e))?;
            let protocol: String = class
                .get_value("URL Protocol")
                .map_err(|e| format!("an incomplete roosync:// handler is already registered; remove it yourself before registering this one ({})", e))?;
            let default: String = class
                .get_value("")
                .map_err(|e| format!("an incomplete roosync:// handler is already registered; remove it yourself before registering this one ({})", e))?;
            if existing == command && protocol.is_empty() && default == "URL:roosync protocol" {
                return Ok(());
            }
            return Err("a different roosync:// handler is already registered; remove it yourself before registering this one".into());
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(format!("could not read the existing roosync:// handler registration: {}", e)),
    }
    let (class, disposition) = hkcu
        .create_subkey("Software\\Classes\\roosync")
        .map_err(|e| format!("could not create the per-user roosync:// class: {}", e))?;
    if disposition == winreg::enums::REG_OPENED_EXISTING_KEY {
        return Err("an incomplete roosync:// handler is already registered; remove it yourself before registering this one".into());
    }
    let written = (|| -> Result<(), String> {
        class
            .set_value("", &"URL:roosync protocol")
            .and_then(|_| class.set_value("URL Protocol", &""))
            .map_err(|e| format!("could not write the per-user roosync:// class: {}", e))?;
        let (open, _) = class
            .create_subkey("shell\\open\\command")
            .map_err(|e| format!("could not create the per-user roosync:// open command: {}", e))?;
        open.set_value("", &command)
            .map_err(|e| format!("could not write the per-user roosync:// open command: {}", e))
    })();
    if written.is_err() {
        let _ = hkcu.delete_subkey_all("Software\\Classes\\roosync");
    }
    written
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
    let exe = crate::firewall::plain_path(&exe_path()?);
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
fn plutil_extract(path: &std::path::Path, key: &str, format: &str) -> Result<String, String> {
    let output = Command::new("/usr/bin/plutil")
        .args(["-extract", key, format, "-o", "-"])
        .arg(path)
        .output()
        .map_err(|e| e.to_string())?;
    if !output.status.success() {
        return Err(format!(
            "could not read {} from the sign-in registration: {}",
            key,
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

#[cfg(target_os = "macos")]
fn plist_matches_this_copy(path: &std::path::Path) -> Result<bool, String> {
    let label = plutil_extract(path, "Label", "raw")?;
    if label.trim() != "com.roosync.agent" {
        return Ok(false);
    }
    let args = plutil_extract(path, "ProgramArguments", "json")?;
    let exe = exe_path()?;
    let parsed: Vec<String> = serde_json::from_str(&args).map_err(|e| format!("could not parse the sign-in registration arguments: {}", e))?;
    Ok(parsed == vec![exe, "agent".to_string()])
}

#[cfg(target_os = "macos")]
pub fn register_agent() -> Result<(), String> {
    use std::io::Write;
    let exe = exe_path()?;
    let path = launch_agent_path()?;
    let uid = current_uid()?;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    let plist = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n<dict>\n\t<key>Label</key>\n\t<string>com.roosync.agent</string>\n\t<key>ProgramArguments</key>\n\t<array>\n\t\t<string>{}</string>\n\t\t<string>agent</string>\n\t</array>\n\t<key>RunAtLoad</key>\n\t<true/>\n</dict>\n</plist>\n",
        xml_escape(&exe)
    );
    let written = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&path)
        .and_then(|mut f| f.write_all(plist.as_bytes()));
    if let Err(e) = written {
        if e.kind() == std::io::ErrorKind::AlreadyExists {
            return Err(format!(
                "a sign-in registration already exists at {}; remove it yourself before registering again",
                path.display()
            ));
        }
        return Err(e.to_string());
    }
    let bootstrap = Command::new("/bin/launchctl")
        .args(["bootstrap", &format!("gui/{}", uid), &path.to_string_lossy()])
        .output();
    let outcome = match bootstrap {
        Ok(out) if out.status.success() => Ok(()),
        Ok(out) => Err(format!(
            "launchctl could not load the sign-in service: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        )),
        Err(e) => Err(format!("could not run launchctl: {}", e)),
    };
    if outcome.is_err() {
        let _ = std::fs::remove_file(&path);
    }
    outcome
}

#[cfg(target_os = "macos")]
fn current_uid() -> Result<u32, String> {
    let output = Command::new("id").args(["-u"]).output().map_err(|e| e.to_string())?;
    if !output.status.success() {
        return Err(format!("id -u failed: {}", String::from_utf8_lossy(&output.stderr).trim()));
    }
    String::from_utf8_lossy(&output.stdout)
        .trim()
        .parse::<u32>()
        .map_err(|e| format!("could not parse id -u output: {}", e))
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
    if !plist_matches_this_copy(&path)? {
        return Err(format!(
            "the sign-in registration at {} belongs to a different copy of RooSync; remove it yourself",
            path.display()
        ));
    }
    let uid = current_uid()?;
    let service = format!("gui/{}/com.roosync.agent", uid);
    let printed = Command::new("/bin/launchctl")
        .args(["print", &service])
        .output()
        .map_err(|e| format!("could not run launchctl print: {}", e))?;
    if printed.status.success() {
        let exe = exe_path()?;
        let body = String::from_utf8_lossy(&printed.stdout);
        if !body.contains(&exe) {
            return Err("the loaded sign-in service belongs to a different copy of RooSync; leaving it alone".into());
        }
        let output = Command::new("/bin/launchctl")
            .args(["bootout", &service])
            .output()
            .map_err(|e| format!("could not run launchctl bootout: {}", e))?;
        if !output.status.success() {
            return Err(format!(
                "launchctl could not unload the sign-in service: {}",
                String::from_utf8_lossy(&output.stderr).trim()
            ));
        }
    } else {
        let stderr = String::from_utf8_lossy(&printed.stderr);
        if !stderr.contains("Could not find service") {
            return Err(format!(
                "launchctl print failed: {}",
                stderr.trim()
            ));
        }
    }
    std::fs::remove_file(&path).map_err(|e| e.to_string())
}

#[cfg(target_os = "macos")]
fn xml_escape(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for c in raw.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(c),
        }
    }
    out
}
