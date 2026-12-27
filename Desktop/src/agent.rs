use std::time::{Duration, Instant};

pub fn agent_loop() -> Result<(), String> {
    let dir = crate::engine::state_dir()?;
    let pid_path = format!("{}/agent.pid", dir);
    if let Some(pid) = crate::engine::read_pid_file(&pid_path) {
        if pid != std::process::id() {
            if let Ok(exe) = std::env::current_exe() {
                let exe = exe.canonicalize().unwrap_or(exe);
                if crate::engine::process_matches(pid, &exe.to_string_lossy()) {
                    return Err(format!("another RooSync agent is already running (pid {})", pid));
                }
            }
        }
    }
    crate::engine::write_pid_file(&pid_path, std::process::id())?;
    let _pid_cleanup = scopeguard_pid(&pid_path);
    let mut engine: Option<std::process::Child> = None;
    let mut last_policy: Option<Instant> = None;
    loop {
        if let Some(child) = engine.as_mut() {
            match child.try_wait() {
                Ok(Some(_)) => engine = None,
                Ok(None) => {}
                Err(_) => engine = None,
            }
        }
        if engine.is_none() && !crate::engine::engine_running() {
            match crate::syncconfig::syncthing_config_path() {
                Err(e) => crate::engine::log_line(&format!("roosync agent: {}", e)),
                Ok(config_path) => {
                    let home = std::path::Path::new(&config_path)
                        .parent()
                        .map(|p| p.to_string_lossy().to_string())
                        .unwrap_or_default();
                    match crate::engine::spawn_engine(&home, crate::engine::Supervisor::RooSync) {
                        Err(e) => crate::engine::log_line(&format!("roosync agent: {}", e)),
                        Ok(started) => engine = Some(started),
                    }
                }
            }
        }
        if last_policy.is_none_or(|at| at.elapsed() >= Duration::from_secs(15)) {
            last_policy = Some(Instant::now());
            match crate::syncconfig::open_cached_syncthing() {
                Err(_) => crate::syncconfig::invalidate_config_cache(),
                Ok(client) => {
                    if crate::syncconfig::rest_reachable_now(&client) {
                        crate::transfers::report_current_network(&client, false);
                        if let Err(e) = crate::policy::apply_power_policy(&client) {
                            crate::engine::log_line(&format!("roosync agent: {}", e));
                        }
                        if let Err(e) = crate::policy::restrict_new_devices(&client) {
                            crate::engine::log_line(&format!("roosync agent: {}", e));
                        }
                    } else {
                        crate::syncconfig::invalidate_config_cache();
                    }
                }
            }
        }
        std::thread::sleep(Duration::from_secs(5));
    }
}

struct PidGuard(String);

impl Drop for PidGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

fn scopeguard_pid(path: &str) -> PidGuard {
    PidGuard(path.to_string())
}
