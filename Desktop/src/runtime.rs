use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use sysinfo::{ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};

const OTHER_COMMANDS: [&str; 9] = [
    "cli",
    "decrypt",
    "generate",
    "paths",
    "version",
    "device-id",
    "upgrade",
    "debug",
    "browser",
];

#[derive(PartialEq)]
pub struct Instance {
    pub config: Option<PathBuf>,
    pub gui_address: Option<String>,
}

pub fn canonical(path: PathBuf) -> PathBuf {
    std::fs::canonicalize(&path).unwrap_or(path)
}

pub fn select(binaries: &[PathBuf]) -> Result<(PathBuf, Vec<Instance>), String> {
    let mut sys = System::new();
    sys.refresh_processes_specifics(
        ProcessesToUpdate::All,
        ProcessRefreshKind::new()
            .with_exe(UpdateKind::Always)
            .with_user(UpdateKind::Always),
    );
    let me = sysinfo::get_current_pid()
        .ok()
        .and_then(|pid| sys.process(pid))
        .and_then(|p| p.user_id())
        .cloned()
        .ok_or("could not read the current user to look for a running Syncthing")?;
    for binary in binaries {
        let real = canonical(binary.clone());
        let pids: Vec<_> = sys
            .processes()
            .iter()
            .filter(|(_, p)| p.user_id() == Some(&me) && p.exe() == Some(real.as_path()))
            .map(|(pid, _)| *pid)
            .collect();
        if pids.is_empty() {
            continue;
        }
        sys.refresh_processes_specifics(
            ProcessesToUpdate::Some(&pids),
            ProcessRefreshKind::new()
                .with_cmd(UpdateKind::Always)
                .with_cwd(UpdateKind::Always),
        );
        let mut found = Vec::new();
        for pid in &pids {
            let Some(process) = sys.process(*pid) else {
                continue;
            };
            let args: Vec<String> = process
                .cmd()
                .iter()
                .skip(1)
                .map(|a| OsStr::new(a).to_string_lossy().into_owned())
                .collect();
            if let Some(instance) = parse(&args, process.cwd())? {
                if !found.contains(&instance) {
                    found.push(instance);
                }
            }
        }
        return Ok((binary.clone(), found));
    }
    Ok((binaries[0].clone(), Vec::new()))
}

fn parse(args: &[String], cwd: Option<&Path>) -> Result<Option<Instance>, String> {
    let (mut home, mut config, mut gui) = (None, None, None);
    let mut positional: Vec<&str> = Vec::new();
    let mut rest = args.iter().peekable();
    while let Some(arg) = rest.next() {
        let (name, inline) = match arg.split_once('=') {
            Some((name, value)) if name.starts_with("--") => (name, Some(value.to_string())),
            _ => (arg.as_str(), None),
        };
        let slot = match name {
            "--home" | "-H" => Some(&mut home),
            "--config" | "-C" => Some(&mut config),
            "--gui-address" => Some(&mut gui),
            _ => None,
        };
        match (slot, inline) {
            (Some(slot), Some(value)) => *slot = Some(value),
            (Some(slot), None) => {
                let value = rest
                    .next()
                    .ok_or("a running Syncthing has a home or GUI flag without a value")?;
                *slot = Some(value.clone());
            }
            (None, _) if !arg.starts_with('-') => positional.push(arg.as_str()),
            _ => {}
        }
    }
    if positional.iter().any(|a| OTHER_COMMANDS.contains(a)) {
        return Ok(None);
    }
    let config = match config.or(home).filter(|d| !d.is_empty()) {
        None => None,
        Some(dir) => {
            let dir = PathBuf::from(dir);
            let missing = "could not read the working directory of the running Syncthing";
            let dir = if dir.is_absolute() {
                dir
            } else {
                cwd.ok_or(missing)?.join(dir)
            };
            Some(canonical(dir.join("config.xml")))
        }
    };
    Ok(Some(Instance {
        config,
        gui_address: gui.filter(|g| !g.is_empty()),
    }))
}
