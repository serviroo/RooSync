#[cfg(target_os = "windows")]
use std::process::Command;
#[cfg(target_os = "windows")]
use std::sync::Mutex;

#[cfg(target_os = "windows")]
static CACHE: Mutex<Option<(std::time::Instant, String, bool)>> = Mutex::new(None);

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
/// on the plain path; a verbatim UNC prefix maps back to the \\server form.
#[cfg(target_os = "windows")]
pub(crate) fn plain_path(program: &str) -> String {
    if let Some(rest) = program.strip_prefix("\\\\?\\UNC\\") {
        return format!("\\\\{}", rest);
    }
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
/// Cached for 15 seconds per program path so refresh cycles do not spawn powershell every time.
#[cfg(target_os = "windows")]
pub fn engine_rule_exists(program: &str) -> bool {
    let program = &plain_path(program);
    {
        let guard = CACHE.lock().unwrap();
        if let Some((when, cached_program, value)) = &*guard {
            if when.elapsed() < std::time::Duration::from_secs(15) && cached_program == program {
                return *value;
            }
        }
    }
    let value = check_rule(program);
    let mut guard = CACHE.lock().unwrap();
    *guard = Some((std::time::Instant::now(), program.clone(), value));
    value
}

#[cfg(not(target_os = "windows"))]
pub fn engine_rule_exists(_program: &str) -> bool {
    true
}

/// Runs one elevated step (UAC prompt) that adds a program-scoped inbound allow
/// rule for the engine, covering TCP and UDP on all profiles. A cancelled prompt,
/// a failed elevated command and a rule that never appears are all errors.
#[cfg(target_os = "windows")]
pub fn request_allow_rule(program: &str) -> Result<(), String> {
    let program = &plain_path(program);
    let netsh_args = format!(
        "advfirewall firewall add rule name=\"RooSync\" dir=in action=allow program=\"{}\" profile=any enable=yes",
        program.replace('"', "")
    );
    let script = format!(
        "try {{ $p = Start-Process -FilePath netsh.exe -Verb RunAs -Wait -PassThru -ErrorAction Stop -WindowStyle Hidden -ArgumentList '{}'; exit $p.ExitCode }} catch {{ if ($_.Exception.Message -match 'cancel') {{ exit 1223 }}; exit 2 }}",
        netsh_args.replace('\'', "''")
    );
    let status = hidden(&mut Command::new("powershell.exe"))
        .args(["-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", &script])
        .status()
        .map_err(|e| format!("could not start the elevated firewall change: {}", e))?;
    {
        let mut guard = CACHE.lock().unwrap();
        *guard = None;
    }
    match status.code() {
        Some(0) => {
            if check_rule(program) {
                Ok(())
            } else {
                Err("the elevated change finished but no enabled inbound allow rule exists for the engine".into())
            }
        }
        Some(1223) => Err("the firewall change was canceled at the prompt".into()),
        Some(code) => Err(format!("the elevated firewall change failed (exit {})", code)),
        None => Err("the elevated firewall change was interrupted".into()),
    }
}

#[cfg(not(target_os = "windows"))]
pub fn request_allow_rule(_program: &str) -> Result<(), String> {
    Err("firewall rules only apply on Windows".into())
}
