#[cfg(target_os = "windows")]
use std::process::Command;
#[cfg(target_os = "windows")]
use std::sync::Mutex;

#[cfg(target_os = "windows")]
static CACHE: Mutex<Option<(std::time::Instant, bool)>> = Mutex::new(None);

#[cfg(target_os = "windows")]
fn hidden(cmd: &mut Command) -> &mut Command {
    use std::os::windows::process::CommandExt;
    cmd.creation_flags(0x08000000)
}

#[cfg(target_os = "windows")]
fn powershell_escape(value: &str) -> String {
    value.replace('\'', "''")
}

/// std::fs::canonicalize on Windows returns verbatim paths with a \\?\ prefix,
/// which netsh rejects as invalid. Strip it so the rule and the detection agree
/// on the plain path.
#[cfg(target_os = "windows")]
fn plain_path(program: &str) -> String {
    program.strip_prefix("\\\\?\\").unwrap_or(program).to_string()
}

#[cfg(target_os = "windows")]
fn check_rule(program: &str) -> bool {
    let escaped = powershell_escape(program);
    let script = format!(
        "$p='{}';$found=$false;Get-NetFirewallRule -Direction Inbound -Action Allow -Enabled True -ErrorAction SilentlyContinue | ForEach-Object {{ $app = $_ | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue; if ($app.Program -eq $p) {{ $found = $true }} }}; if ($found) {{ 'yes' }} else {{ 'no' }}",
        escaped
    );
    let output = hidden(&mut Command::new("powershell.exe"))
        .args(["-NoProfile", "-NonInteractive", "-Command", &script])
        .output();
    match output {
        Ok(out) => String::from_utf8_lossy(&out.stdout).trim().eq_ignore_ascii_case("yes"),
        Err(_) => false,
    }
}

/// True when an enabled inbound allow firewall rule exists for the engine program path.
/// Cached for 15 seconds so refresh cycles do not spawn powershell every time.
#[cfg(target_os = "windows")]
pub fn engine_rule_exists(program: &str) -> bool {
    let program = &plain_path(program);
    {
        let guard = CACHE.lock().unwrap();
        if let Some((when, value)) = *guard {
            if when.elapsed() < std::time::Duration::from_secs(15) {
                return value;
            }
        }
    }
    let value = check_rule(program);
    let mut guard = CACHE.lock().unwrap();
    *guard = Some((std::time::Instant::now(), value));
    value
}

#[cfg(not(target_os = "windows"))]
pub fn engine_rule_exists(_program: &str) -> bool {
    true
}

/// Runs one elevated step (UAC prompt) that adds a program-scoped inbound allow
/// rule for the engine, covering TCP and UDP on all profiles. If the user cancels
/// the UAC prompt this returns an error; callers treat that as "no change".
#[cfg(target_os = "windows")]
pub fn request_allow_rule(program: &str) -> Result<(), String> {
    let program = &plain_path(program);
    let netsh_args = format!(
        "advfirewall firewall add rule name=\"RooSync\" dir=in action=allow program=\"{}\" profile=any enable=yes",
        program.replace('"', "")
    );
    let script = format!(
        "Start-Process -FilePath netsh.exe -Verb RunAs -Wait -ArgumentList '{}'",
        netsh_args.replace('\'', "''")
    );
    let status = hidden(&mut Command::new("powershell.exe"))
        .args(["-NoProfile", "-NonInteractive", "-Command", &script])
        .status()
        .map_err(|e| e.to_string())?;
    {
        let mut guard = CACHE.lock().unwrap();
        *guard = None;
    }
    if status.success() {
        Ok(())
    } else {
        Err("the firewall change was not completed".into())
    }
}

#[cfg(not(target_os = "windows"))]
pub fn request_allow_rule(_program: &str) -> Result<(), String> {
    Err("firewall rules only apply on Windows".into())
}
