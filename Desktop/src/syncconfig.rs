use std::fmt::Write as _;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

pub fn syncthing_binary_candidates() -> Vec<String> {
    #[cfg(target_os = "macos")]
    return vec![
        "syncthing".into(),
        "/Applications/Syncthing.app/Contents/Resources/syncthing".into(),
        "/opt/homebrew/bin/syncthing".into(),
        "/usr/local/bin/syncthing".into(),
    ];
    #[cfg(target_os = "windows")]
    return vec![
        "syncthing.exe".into(),
        "C:\\Program Files\\Syncthing\\syncthing.exe".into(),
    ];
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    vec![
        "syncthing".into(),
        "/usr/bin/syncthing".into(),
        "/usr/local/bin/syncthing".into(),
        "/snap/bin/syncthing".into(),
    ]
}

pub fn find_binary(candidates: &[String]) -> Result<String, String> {
    let mut tried = Vec::new();
    for candidate in candidates {
        if candidate.contains('/') || candidate.contains('\\') {
            if Path::new(candidate).exists() {
                return Ok(candidate.clone());
            }
        } else {
            #[cfg(not(windows))]
            let path_var = std::env::var("PATH").unwrap_or_default();
            #[cfg(windows)]
            let path_var = std::env::var("PATH").unwrap_or_default();
            for dir in path_var.split(if cfg!(windows) { ';' } else { ':' }) {
                let probe = Path::new(dir).join(candidate);
                if probe.exists() {
                    return Ok(candidate.clone());
                }
            }
        }
        tried.push(candidate.clone());
    }
    Err(format!("no executable found (tried {})", tried.join(", ")))
}

pub fn syncthing_config_path() -> Result<String, String> {
    let mut candidates = syncthing_binary_candidates();
    if let Ok(engine) = crate::engine::engine_binary() {
        candidates.insert(0, engine);
    }
    let binary = find_binary(&candidates).map_err(|e| {
        format!("Syncthing is not installed or not on PATH: {}\nInstall it from https://syncthing.net/downloads/ first", e)
    })?;
    let output = Command::new(&binary)
        .arg("paths")
        .output()
        .map_err(|e| format!("could not query Syncthing paths: {}", e))?;
    let text = String::from_utf8_lossy(&output.stdout);
    let lines: Vec<&str> = text.lines().collect();
    for (i, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        if !trimmed.starts_with("Configuration file") {
            continue;
        }
        let rest = trimmed.trim_start_matches("Configuration file").trim().trim_start_matches(':').trim();
        if !rest.is_empty() {
            return Ok(rest.to_string());
        }
        for candidate in lines.iter().skip(i + 1) {
            let candidate = candidate.trim();
            if !candidate.is_empty() {
                return Ok(candidate.to_string());
            }
        }
    }
    Err("could not find the configuration file path in `syncthing paths` output".into())
}

#[derive(Debug, Clone)]
pub struct GuiConfig {
    pub address: String,
    pub api_key: String,
    pub tls: bool,
    pub config_dir: PathBuf,
}

pub fn load_gui_config(path: &str) -> Result<GuiConfig, String> {
    let data = std::fs::read_to_string(path).map_err(|e| format!("could not read the Syncthing configuration: {}", e))?;
    let mut address = String::new();
    let mut api_key = String::new();
    let mut tls = false;
    if let Some(gui_start) = data.find("<gui") {
        let gui_section = &data[gui_start..];
        if let Some(attr_pos) = gui_section.find("tls=\"true\"") {
            if attr_pos < gui_section.find('>').unwrap_or(usize::MAX) {
                tls = true;
            }
        }
        if let Some(addr_start) = gui_section.find("<address>") {
            if let Some(addr_end) = gui_section[addr_start..].find("</address>") {
                address = gui_section[addr_start + 9..addr_start + addr_end].to_string();
            }
        }
        if let Some(key_start) = gui_section.find("<apikey>") {
            if let Some(key_end) = gui_section[key_start..].find("</apikey>") {
                api_key = gui_section[key_start + 8..key_start + key_end].to_string();
            }
        }
    }
    if address.is_empty() || api_key.is_empty() {
        return Err("the Syncthing configuration has no GUI address or API key yet; open Syncthing once to finish its setup".into());
    }
    let config_dir = Path::new(path).parent().unwrap_or(Path::new("/")).to_path_buf();
    Ok(GuiConfig {
        address,
        api_key,
        tls,
        config_dir,
    })
}

pub struct RestClient {
    pub base: String,
    pub api_key: String,
    pub config_dir: PathBuf,
    pub unix_socket: Option<String>,
}

pub fn new_rest_client(config: &GuiConfig) -> Result<RestClient, String> {
    if config.address.starts_with('/') || config.address.starts_with("unix://") {
        let socket = config.address.trim_start_matches("unix://");
        if !Path::new(socket).is_absolute() {
            return Err(format!("the Syncthing GUI socket {:?} is not an absolute path", socket));
        }
        let scheme = if config.tls { "https" } else { "http" };
        return Ok(RestClient {
            base: format!("{}://localhost", scheme),
            api_key: config.api_key.clone(),
            config_dir: config.config_dir.clone(),
            unix_socket: Some(socket.to_string()),
        });
    }
    let (host_raw, port) = match config.address.rsplit_once(':') {
        Some((h, p)) => (h, p),
        None => return Err(format!("the Syncthing GUI address {:?} is not a host and port", config.address)),
    };
    let mut host = host_raw.trim_matches(['[', ']']).to_string();
    if host.is_empty() || host == "0.0.0.0" {
        host = "127.0.0.1".into();
    } else if host == "::" {
        host = "::1".into();
    }
    let ip: std::net::IpAddr = host
        .parse()
        .map_err(|_| format!("the Syncthing GUI listens on {:?}, not a numeric loopback or wildcard address; roosync only manages a loopback GUI for safety", config.address))?;
    if !ip.is_loopback() {
        return Err(format!("the Syncthing GUI listens on {:?}, not a numeric loopback or wildcard address; roosync only manages a loopback GUI for safety", config.address));
    }
    let scheme = if config.tls { "https" } else { "http" };
    let hostport = if ip.is_ipv6() {
        format!("[{}]:{}", ip, port)
    } else {
        format!("{}:{}", ip, port)
    };
    Ok(RestClient {
        base: format!("{}://{}", scheme, hostport),
        api_key: config.api_key.clone(),
        config_dir: config.config_dir.clone(),
        unix_socket: None,
    })
}

pub struct RestStatusError {
    pub status_code: u16,
    pub status: String,
    pub body: String,
}

impl std::fmt::Display for RestStatusError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "the Syncthing GUI answered {}: {}", self.status, self.body)
    }
}

pub enum RestOutcome {
    Ok(Vec<u8>),
    Status(RestStatusError),
    Failed(String),
}

impl RestClient {
    pub fn do_request(&self, method: &str, path: &str, body: Option<&[u8]>) -> Result<Vec<u8>, String> {
        match self.do_full(method, path, body) {
            RestOutcome::Ok(data) => Ok(data),
            RestOutcome::Status(err) => Err(err.to_string()),
            RestOutcome::Failed(err) => Err(err),
        }
    }

    pub fn do_full(&self, method: &str, path: &str, body: Option<&[u8]>) -> RestOutcome {
        if let Some(socket) = &self.unix_socket {
            return self.do_unix(socket, method, path, body);
        }
        let url = format!("{}{}", self.base, path);
        let agent = ureq::agent();
        let result = match (method, body) {
            ("GET", None) => agent.get(&url).header("X-API-Key", &self.api_key).call(),
            ("DELETE", None) => agent.delete(&url).header("X-API-Key", &self.api_key).call(),
            ("POST", data) => {
                let bytes: &[u8] = data.unwrap_or(b"");
                agent
                    .post(&url)
                    .header("X-API-Key", &self.api_key)
                    .header("Content-Type", "application/json")
                    .send(bytes)
            }
            (_, data) => {
                let bytes: &[u8] = data.unwrap_or(b"");
                agent
                    .patch(&url)
                    .header("X-API-Key", &self.api_key)
                    .header("Content-Type", "application/json")
                    .send(bytes)
            }
        };
        match result {
            Ok(mut response) => {
                let mut data = Vec::new();
                match response.body_mut().as_reader().take(8 << 20).read_to_end(&mut data) {
                    Ok(_) => RestOutcome::Ok(data),
                    Err(e) => RestOutcome::Failed(format!("could not read the Syncthing GUI response: {}", e)),
                }
            }
            Err(ureq::Error::StatusCode(code)) => RestOutcome::Status(RestStatusError {
                status_code: code,
                status: code.to_string(),
                body: String::new(),
            }),
            Err(e) => RestOutcome::Failed(format!("the Syncthing GUI did not answer on loopback: {}", e)),
        }
    }

    #[cfg(unix)]
    fn do_unix(&self, socket: &str, method: &str, path: &str, body: Option<&[u8]>) -> RestOutcome {
        use std::io::Write;
        use std::os::unix::net::UnixStream;
        let stream = UnixStream::connect(socket);
        let mut stream = match stream {
            Ok(s) => s,
            Err(e) => return RestOutcome::Failed(format!("the Syncthing GUI did not answer on loopback: {}", e)),
        };
        let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
        let mut request = format!(
            "{} {} HTTP/1.1\r\nHost: localhost\r\nX-API-Key: {}\r\nConnection: close\r\n",
            method, path, self.api_key
        );
        if let Some(data) = body {
            let _ = write!(request, "Content-Type: application/json\r\nContent-Length: {}\r\n", data.len());
        }
        request.push_str("\r\n");
        if stream.write_all(request.as_bytes()).is_err() {
            return RestOutcome::Failed("the Syncthing GUI did not answer on loopback".into());
        }
        if let Some(data) = body {
            if stream.write_all(data).is_err() {
                return RestOutcome::Failed("the Syncthing GUI did not answer on loopback".into());
            }
        }
        let mut raw = Vec::new();
        if stream.take(8 << 20).read_to_end(&mut raw).is_err() {
            return RestOutcome::Failed("could not read the Syncthing GUI response".into());
        }
        parse_raw_http(&raw)
    }

    #[cfg(not(unix))]
    fn do_unix(&self, _socket: &str, _method: &str, _path: &str, _body: Option<&[u8]>) -> RestOutcome {
        RestOutcome::Failed("unix sockets are not supported on this platform".into())
    }
}

fn parse_raw_http(raw: &[u8]) -> RestOutcome {
    let text = String::from_utf8_lossy(raw);
    let mut parts = text.splitn(2, "\r\n\r\n");
    let head = parts.next().unwrap_or("");
    let body = parts.next().unwrap_or("").as_bytes().to_vec();
    let status_code = head
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);
    let status = head.lines().next().unwrap_or("").to_string();
    let chunked = head.to_ascii_lowercase().contains("transfer-encoding: chunked");
    let body = if chunked { decode_chunked(&body) } else { body };
    if !(200..300).contains(&status_code) {
        return RestOutcome::Status(RestStatusError {
            status_code,
            status: status.trim_start_matches("HTTP/1.1 ").trim_start_matches("HTTP/1.0 ").to_string(),
            body: String::from_utf8_lossy(&body).trim().to_string(),
        });
    }
    RestOutcome::Ok(body)
}

fn decode_chunked(raw: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut pos = 0;
    loop {
        let mut end = pos;
        while end + 1 < raw.len() && !(raw[end] == b'\r' && raw[end + 1] == b'\n') {
            end += 1;
        }
        if end + 1 >= raw.len() {
            break;
        }
        let size_text = String::from_utf8_lossy(&raw[pos..end]);
        let size = usize::from_str_radix(size_text.trim(), 16).unwrap_or(0);
        pos = end + 2;
        if size == 0 {
            break;
        }
        if pos + size > raw.len() {
            break;
        }
        out.extend_from_slice(&raw[pos..pos + size]);
        pos += size + 2;
    }
    out
}

pub fn rest_status_of(err: &str) -> Option<u16> {
    if err.contains("404") {
        return Some(404);
    }
    None
}

pub fn require_roosync(client: &RestClient) -> Result<(), String> {
    match client.do_full("GET", "/rest/roosync/v1/folders", None) {
        RestOutcome::Ok(_) => Ok(()),
        RestOutcome::Status(err) if err.status_code == 404 => Err("this Syncthing daemon does not carry the RooSync profile extension; pairing and folder sharing need the RooSync desktop engine running the existing profile, not a stock syncthing".into()),
        RestOutcome::Status(err) => Err(err.to_string()),
        RestOutcome::Failed(err) => Err(err),
    }
}

pub fn open_local_syncthing() -> Result<RestClient, String> {
    let path = syncthing_config_path()?;
    let config = load_gui_config(&path)?;
    new_rest_client(&config)
}

pub fn load_local_gui_config() -> Result<GuiConfig, String> {
    let path = syncthing_config_path()?;
    load_gui_config(&path)
}

pub fn rest_alive(config: &GuiConfig) -> bool {
    let client = match new_rest_client(config) {
        Ok(c) => c,
        Err(_) => return false,
    };
    matches!(client.do_full("GET", "/rest/system/status", None), RestOutcome::Ok(_))
}

pub fn rest_reachable_now(client: &RestClient) -> bool {
    matches!(client.do_full("GET", "/rest/system/status", None), RestOutcome::Ok(_))
}

pub fn write_idempotent_helper() {
    let _ = Duration::from_secs(0);
}
