use std::io::Write;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

pub fn state_dir() -> Result<String, String> {
    if let Ok(explicit) = std::env::var("ROOSYNC_STATE_DIR") {
        if explicit.is_empty() {
            return Err("ROOSYNC_STATE_DIR is set but empty".into());
        }
        let path = Path::new(&explicit);
        if !path.is_absolute() {
            return Err(format!("ROOSYNC_STATE_DIR must be an absolute path, got {}", explicit));
        }
        std::fs::create_dir_all(path).map_err(|e| format!("could not create the RooSync state directory: {}", e))?;
        return Ok(explicit);
    }
    let base = dirs::config_dir().ok_or("could not find the user config directory")?;
    let dir = base.join("RooSync");
    std::fs::create_dir_all(&dir).map_err(|e| format!("could not create the RooSync state directory: {}", e))?;
    Ok(dir.to_string_lossy().to_string())
}

pub fn engine_binary_name() -> &'static str {
    if cfg!(windows) {
        "roosync-engine.exe"
    } else {
        "roosync-engine"
    }
}

pub fn engine_binary() -> Result<String, String> {
    if let Ok(override_path) = std::env::var("ROOSYNC_ENGINE") {
        if !override_path.is_empty() {
            if Path::new(&override_path).exists() {
                return Ok(override_path);
            }
            return Err(format!("ROOSYNC_ENGINE points at {}, which does not exist", override_path));
        }
    }
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let exe = exe.canonicalize().unwrap_or(exe);
    let candidate = exe
        .parent()
        .map(|p| p.join(engine_binary_name()))
        .ok_or("could not locate the app directory")?;
    if candidate.exists() {
        return Ok(candidate.to_string_lossy().to_string());
    }
    Err(format!(
        "the RooSync engine {} is missing next to this app; reinstall the RooSync desktop package",
        engine_binary_name()
    ))
}

pub fn write_pid_file(path: &str, pid: u32) -> Result<(), String> {
    std::fs::write(path, pid.to_string()).map_err(|e| e.to_string())
}

pub fn read_pid_file(path: &str) -> Option<u32> {
    let data = std::fs::read_to_string(path).ok()?;
    let pid: u32 = data.trim().parse().ok()?;
    if pid == 0 {
        return None;
    }
    Some(pid)
}

#[cfg(target_os = "linux")]
pub fn process_matches(pid: u32, binary: &str) -> bool {
    let exe_link = format!("/proc/{}/exe", pid);
    let target = match std::fs::read_link(&exe_link) {
        Ok(t) => t,
        Err(_) => return false,
    };
    let expected = Path::new(binary)
        .canonicalize()
        .unwrap_or_else(|_| Path::new(binary).to_path_buf());
    target == expected
}

#[cfg(target_os = "macos")]
pub fn process_matches(pid: u32, binary: &str) -> bool {
    unsafe extern "C" {
        fn proc_pidpath(pid: i32, buffer: *mut std::ffi::c_void, buffersize: u32) -> i32;
    }
    let Ok(pid_i32) = i32::try_from(pid) else {
        return false;
    };
    let mut buf = [0u8; 4096];
    let len = unsafe { proc_pidpath(pid_i32, buf.as_mut_ptr().cast(), buf.len() as u32) };
    if len <= 0 {
        return false;
    }
    let comm = String::from_utf8_lossy(&buf[..len as usize]);
    let comm_path = Path::new(comm.as_ref())
        .canonicalize()
        .unwrap_or_else(|_| Path::new(comm.as_ref()).to_path_buf());
    let expected = Path::new(binary)
        .canonicalize()
        .unwrap_or_else(|_| Path::new(binary).to_path_buf());
    comm_path == expected
}

#[cfg(windows)]
pub fn process_matches(pid: u32, binary: &str) -> bool {
    #[link(name = "kernel32")]
    extern "system" {
        fn OpenProcess(access: u32, inherit: i32, pid: u32) -> isize;
        fn CloseHandle(handle: isize) -> i32;
        fn QueryFullProcessImageNameW(handle: isize, flags: u32, name: *mut u16, size: *mut u32) -> i32;
    }
    unsafe {
        let handle = OpenProcess(0x1000, 0, pid);
        if handle == 0 {
            return false;
        }
        let mut buffer = [0u16; 1024];
        let mut size = 1024u32;
        let ok = QueryFullProcessImageNameW(handle, 0, buffer.as_mut_ptr(), &mut size);
        CloseHandle(handle);
        if ok == 0 {
            return false;
        }
        let path = String::from_utf16_lossy(&buffer[..size as usize]);
        let expected = Path::new(binary)
            .canonicalize()
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or_else(|_| binary.to_string());
        crate::firewall::plain_path(&path).eq_ignore_ascii_case(&crate::firewall::plain_path(&expected))
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
pub fn process_matches(_pid: u32, _binary: &str) -> bool {
    false
}

pub fn engine_running() -> bool {
    let dir = match state_dir() {
        Ok(d) => d,
        Err(_) => return false,
    };
    let pid = match read_pid_file(&format!("{}/engine.pid", dir)) {
        Some(p) => p,
        None => return false,
    };
    let binary = match engine_binary() {
        Ok(b) => b,
        Err(_) => return false,
    };
    process_matches(pid, &binary)
}

pub(crate) enum Supervisor {
    RooSync,
    Syncthing,
}

pub fn start_engine(home: &str) -> Result<u32, String> {
    let mut child = spawn_engine(home, Supervisor::Syncthing)?;
    let pid = child.id();
    std::thread::spawn(move || {
        let _ = child.wait();
    });
    Ok(pid)
}

pub(crate) fn spawn_engine(home: &str, supervisor: Supervisor) -> Result<Child, String> {
    let binary = engine_binary()?;
    let dir = state_dir()?;
    let log_path = format!("{}/engine.log", dir);
    let log_file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_path)
        .map_err(|e| e.to_string())?;
    let log_err = log_file.try_clone().map_err(|e| e.to_string())?;
    let mut command = Command::new(&binary);
    if matches!(supervisor, Supervisor::RooSync) {
        command.env("STMONITORED", "yes");
    }
    let child = command
        .args(["serve", "--home", home, "--no-browser"])
        .stdout(Stdio::from(log_file))
        .stderr(Stdio::from(log_err))
        .spawn()
        .map_err(|e| format!("could not start the RooSync engine: {}", e))?;
    let pid_path = format!("{}/engine.pid", dir);
    let _ = write_pid_file(&pid_path, child.id());
    Ok(child)
}

pub fn wait_for_rest(config: &crate::syncconfig::GuiConfig, timeout_secs: u64) -> Result<(), String> {
    let deadline = Instant::now() + Duration::from_secs(timeout_secs);
    loop {
        if crate::syncconfig::rest_alive(config) {
            return Ok(());
        }
        if Instant::now() > deadline {
            return Err(format!("the engine did not answer on the local REST within {}s", timeout_secs));
        }
        std::thread::sleep(Duration::from_millis(500));
    }
}

pub fn wait_for_port_free(config: &crate::syncconfig::GuiConfig, timeout_secs: u64) {
    let deadline = Instant::now() + Duration::from_secs(timeout_secs);
    while Instant::now() < deadline {
        if !crate::syncconfig::rest_alive(config) {
            return;
        }
        std::thread::sleep(Duration::from_millis(300));
    }
}

#[cfg(target_os = "linux")]
pub fn engine_process_pids(home: &str) -> Vec<u32> {
    let mut pids = Vec::new();
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return pids;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        let Ok(pid) = name.parse::<u32>() else {
            continue;
        };
        let cmdline_path = format!("/proc/{}/cmdline", pid);
        let Ok(raw) = std::fs::read(&cmdline_path) else {
            continue;
        };
        let text = String::from_utf8_lossy(&raw).replace('\0', " ");
        if text.contains("--home") && text.contains(home) {
            pids.push(pid);
        }
    }
    pids
}

#[cfg(not(target_os = "linux"))]
pub fn engine_process_pids(_home: &str) -> Vec<u32> {
    Vec::new()
}

pub fn wait_for_engine_exit(home: &str, timeout_secs: u64) -> bool {
    let deadline = Instant::now() + Duration::from_secs(timeout_secs);
    loop {
        if engine_process_pids(home).is_empty() {
            return true;
        }
        if Instant::now() > deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(300));
    }
}

pub fn wait_for_config_file(path: &str, timeout_secs: u64) -> Result<(), String> {
    let deadline = Instant::now() + Duration::from_secs(timeout_secs);
    loop {
        if Path::new(path).exists() {
            return Ok(());
        }
        if Instant::now() > deadline {
            return Err(format!("the engine did not write its configuration within {}s", timeout_secs));
        }
        std::thread::sleep(Duration::from_millis(500));
    }
}

pub fn ensure_engine_running() -> Result<(), String> {
    let config_path = crate::syncconfig::syncthing_config_path()?;
    let home = Path::new(&config_path)
        .parent()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_default();
    if !Path::new(&config_path).exists() {
        if !engine_running() {
            start_engine(&home)?;
        }
        wait_for_config_file(&config_path, 30)?;
    }
    let config = crate::syncconfig::load_gui_config(&config_path)?;
    if crate::syncconfig::rest_alive(&config) {
        return Ok(());
    }
    if engine_running() {
        let binary = engine_binary()?;
        let dir = state_dir()?;
        let pid = read_pid_file(&format!("{}/engine.pid", dir));
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            if crate::syncconfig::rest_alive(&config) {
                return Ok(());
            }
            let alive = pid.map(|p| process_matches(p, &binary)).unwrap_or(false);
            if !alive {
                break;
            }
            if Instant::now() > deadline {
                return Err("the engine did not answer on the local REST within 30s".into());
            }
            std::thread::sleep(Duration::from_millis(250));
        }
    }
    start_engine(&home)?;
    wait_for_rest(&config, 30)
}

pub fn shutdown_via_rest(client: &crate::syncconfig::RestClient) -> Result<(), String> {
    client.do_request("POST", "/rest/system/shutdown", Some(b""))?;
    Ok(())
}

pub fn log_line(line: &str) {
    let _ = writeln!(std::io::stderr(), "{}", line);
}
