use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

const MAX_RESPONSE: usize = 8 << 20;

#[cfg(any(target_os = "macos", target_os = "windows"))]
pub fn env_dir(name: &str) -> Option<PathBuf> {
    std::env::var_os(name)
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
}

#[cfg(any(target_os = "macos", target_os = "windows"))]
fn nested(base: PathBuf, parts: &[&str]) -> PathBuf {
    parts.iter().fold(base, |path, part| path.join(part))
}

pub fn syncthing_binary_candidates() -> Vec<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        let mut apps = vec![PathBuf::from("/Applications")];
        apps.extend(env_dir("HOME").map(|home| home.join("Applications")));
        let mut out = vec![PathBuf::from("syncthing")];
        for dir in apps {
            let bundle = nested(dir, &["Syncthing.app", "Contents", "Resources"]);
            out.push(nested(bundle, &["syncthing", "syncthing"]));
        }
        out.push("/opt/homebrew/bin/syncthing".into());
        out.push("/usr/local/bin/syncthing".into());
        return out;
    }
    #[cfg(target_os = "windows")]
    {
        let mut out = vec![PathBuf::from("syncthing.exe")];
        if let Some(local) = env_dir("LOCALAPPDATA") {
            out.push(nested(local, &["Programs", "Syncthing", "syncthing.exe"]));
        }
        if let Some(programs) = env_dir("ProgramFiles") {
            out.push(nested(programs, &["Syncthing", "syncthing.exe"]));
        }
        return out;
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    vec![
        "syncthing".into(),
        "/usr/bin/syncthing".into(),
        "/usr/local/bin/syncthing".into(),
        "/snap/bin/syncthing".into(),
    ]
}

fn looks_executable(path: &Path) -> bool {
    let meta = match std::fs::metadata(path) {
        Ok(m) => m,
        Err(_) => return false,
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

fn find_binaries(candidates: &[PathBuf]) -> Vec<PathBuf> {
    let path_var = std::env::var_os("PATH").unwrap_or_default();
    let path_dirs: Vec<PathBuf> = std::env::split_paths(&path_var)
        .filter(|d| d.is_absolute())
        .collect();
    let mut found = Vec::new();
    for candidate in candidates {
        let probes = if candidate.is_absolute() {
            vec![candidate.clone()]
        } else {
            path_dirs.iter().map(|d| d.join(candidate)).collect()
        };
        for probe in probes {
            if looks_executable(&probe) && !found.contains(&probe) {
                found.push(probe);
            }
        }
    }
    found
}

pub fn find_binary(candidates: &[PathBuf]) -> Result<PathBuf, String> {
    match find_binaries(candidates).into_iter().next() {
        Some(found) => Ok(found),
        None => Err(format!("no executable found (tried {:?})", candidates)),
    }
}

fn syncthing_config_path(binary: &Path) -> Result<PathBuf, String> {
    let query = |arg: &str| {
        Command::new(binary)
            .arg(arg)
            .output()
            .map_err(|e| format!("could not query Syncthing paths: {}", e))
    };
    let mut output = query("paths")?;
    if !output.status.success() {
        output = query("--paths")?;
    }
    if !output.status.success() {
        return Err("could not query Syncthing paths: the `syncthing paths` command failed".into());
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let lines: Vec<&str> = text.lines().collect();
    for (i, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        if !trimmed.starts_with("Configuration file") {
            continue;
        }
        let rest = trimmed
            .trim_start_matches("Configuration file")
            .trim()
            .trim_start_matches(':')
            .trim();
        if !rest.is_empty() {
            return Ok(crate::runtime::canonical(PathBuf::from(rest)));
        }
        for candidate in lines.iter().skip(i + 1) {
            let candidate = candidate.trim();
            if !candidate.is_empty() {
                return Ok(crate::runtime::canonical(PathBuf::from(candidate)));
            }
        }
    }
    Err("could not find the configuration file path in `syncthing paths` output".into())
}

pub struct GuiConfig {
    pub unix: bool,
    pub address: String,
    pub api_key: String,
    pub tls: bool,
    pub config_dir: PathBuf,
}

#[derive(serde::Deserialize)]
struct XmlConfiguration {
    gui: XmlGui,
}

#[derive(serde::Deserialize)]
struct XmlGui {
    #[serde(rename = "@tls", default)]
    tls: bool,
    #[serde(default)]
    address: String,
    #[serde(default)]
    apikey: String,
}

fn effective_gui(xml: &XmlGui, gui_override: Option<&str>) -> Result<(bool, String, bool), String> {
    let Some(raw) = gui_override else {
        return Ok((xml.address.starts_with('/'), xml.address.clone(), xml.tls));
    };
    let invalid = "the Syncthing GUI override is not a bare host and port or an http, https, unix or unixs address";
    if let Some((scheme, rest)) = raw.split_once("://") {
        match scheme {
            "unix" | "unixs" => {
                if rest.contains('?') || rest.contains('#') {
                    return Err(invalid.into());
                }
                return Ok((true, rest.to_string(), scheme == "unixs"));
            }
            "http" | "https" => {
                if rest.contains(['@', '/', '?', '#']) {
                    return Err(invalid.into());
                }
                return Ok((false, rest.to_string(), scheme == "https"));
            }
            _ => return Err(invalid.into()),
        }
    }
    if raw.contains(['@', '/', '?', '#']) {
        return Err(invalid.into());
    }
    Ok((false, raw.to_string(), false))
}

pub fn load_gui_config(path: &Path, gui_override: Option<&str>) -> Result<GuiConfig, String> {
    let data = std::fs::read_to_string(path)
        .map_err(|e| format!("could not read the Syncthing configuration: {}", e))?;
    let parsed: XmlConfiguration = quick_xml::de::from_str(&data)
        .map_err(|e| format!("could not parse the Syncthing configuration: {}", e))?;
    let (unix, address, tls) = effective_gui(&parsed.gui, gui_override)?;
    if address.is_empty() || parsed.gui.apikey.is_empty() {
        return Err(
            "the Syncthing configuration has no GUI address or API key yet; open Syncthing once to finish its setup".into(),
        );
    }
    if parsed.gui.apikey.bytes().any(|b| b == b'\r' || b == b'\n') {
        return Err("the Syncthing configuration is not valid".into());
    }
    let config_dir = path.parent().unwrap_or(Path::new("/")).to_path_buf();
    Ok(GuiConfig {
        unix,
        address,
        api_key: parsed.gui.apikey,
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
    if config.unix {
        let socket = config.address.as_str();
        if !Path::new(socket).is_absolute() {
            return Err(format!(
                "the Syncthing GUI socket {:?} is not an absolute path",
                socket
            ));
        }
        let scheme = if config.tls { "https" } else { "http" };
        return Ok(RestClient {
            base: format!("{}://localhost", scheme),
            api_key: config.api_key.clone(),
            config_dir: config.config_dir.clone(),
            unix_socket: Some(socket.to_string()),
        });
    }
    let (host_raw, port_text) = match config.address.rsplit_once(':') {
        Some((h, p)) => (h, p),
        None => {
            return Err(format!(
                "the Syncthing GUI address {:?} is not a host and port",
                config.address
            ))
        }
    };
    let port: u16 = port_text
        .parse()
        .ok()
        .filter(|p: &u16| *p != 0)
        .ok_or("the Syncthing GUI needs a numeric TCP port between 1 and 65535")?;
    let mut host = host_raw.trim_matches(['[', ']']).to_string();
    if host.is_empty() || host == "0.0.0.0" {
        host = "127.0.0.1".into();
    } else if host == "::" {
        host = "::1".into();
    } else if host.eq_ignore_ascii_case("localhost") {
        host = "127.0.0.1".into();
    }
    let ip: std::net::IpAddr = host.parse().map_err(|_| {
        format!(
            "the Syncthing GUI listens on {:?}, not a numeric loopback or wildcard address; roosync only manages a loopback GUI for safety",
            config.address
        )
    })?;
    if !ip.is_loopback() {
        return Err(format!(
            "the Syncthing GUI listens on {:?}, not a numeric loopback or wildcard address; roosync only manages a loopback GUI for safety",
            config.address
        ));
    }
    let scheme = if config.tls { "https" } else { "http" };
    let hostport = std::net::SocketAddr::new(ip, port);
    Ok(RestClient {
        base: format!("{}://{}", scheme, hostport),
        api_key: config.api_key.clone(),
        config_dir: config.config_dir.clone(),
        unix_socket: None,
    })
}

impl RestClient {
    pub fn get(&self, path: &str) -> Result<Vec<u8>, String> {
        if let Some(socket) = &self.unix_socket {
            return self.get_unix(socket, path);
        }
        if self.base.starts_with("https://") {
            return self.get_tls(path);
        }
        let url = format!("{}{}", self.base, path);
        let agent: ureq::Agent = ureq::Agent::config_builder()
            .proxy(None)
            .max_redirects(0)
            .timeout_global(Some(Duration::from_secs(10)))
            .http_status_as_error(false)
            .build()
            .into();
        let result = agent.get(&url).header("X-API-Key", &self.api_key).call();
        match result {
            Ok(mut response) => {
                let code = response.status().as_u16();
                let mut data = Vec::new();
                match response
                    .body_mut()
                    .as_reader()
                    .take(MAX_RESPONSE as u64 + 1)
                    .read_to_end(&mut data)
                {
                    Ok(_) => {
                        if data.len() > MAX_RESPONSE {
                            return Err("the Syncthing GUI response is unreasonably large".into());
                        }
                        if (200..300).contains(&code) {
                            Ok(data)
                        } else {
                            Err(format!("the Syncthing GUI answered status {}", code))
                        }
                    }
                    Err(e) => Err(format!("could not read the Syncthing GUI response: {}", e)),
                }
            }
            Err(e) => Err(format!(
                "the Syncthing GUI did not answer on loopback: {}",
                e
            )),
        }
    }

    #[cfg(unix)]
    fn get_unix(&self, socket: &str, path: &str) -> Result<Vec<u8>, String> {
        use std::io::Write;
        use std::os::unix::net::UnixStream;
        let mut stream = UnixStream::connect(socket)
            .map_err(|e| format!("the Syncthing GUI did not answer on loopback: {}", e))?;
        stream
            .set_read_timeout(Some(Duration::from_secs(10)))
            .map_err(|e| format!("could not configure the Syncthing GUI connection: {}", e))?;
        stream
            .set_write_timeout(Some(Duration::from_secs(10)))
            .map_err(|e| format!("could not configure the Syncthing GUI connection: {}", e))?;
        if self.base.starts_with("https://") {
            return self.exchange_tls(stream, path);
        }
        let request = format!(
            "GET {} HTTP/1.1\r\nHost: localhost\r\nX-API-Key: {}\r\nConnection: close\r\n\r\n",
            path, self.api_key
        );
        stream
            .write_all(request.as_bytes())
            .map_err(|e| format!("the Syncthing GUI did not answer on loopback: {}", e))?;
        let mut raw = Vec::new();
        stream
            .take(MAX_RESPONSE as u64 + 1)
            .read_to_end(&mut raw)
            .map_err(|e| format!("could not read the Syncthing GUI response: {}", e))?;
        if raw.len() > MAX_RESPONSE {
            return Err("the Syncthing GUI response is unreasonably large".into());
        }
        parse_raw_http(&raw)
    }

    #[cfg(not(unix))]
    fn get_unix(&self, _socket: &str, _path: &str) -> Result<Vec<u8>, String> {
        Err("unix sockets are not supported on this platform".into())
    }

    fn get_tls(&self, path: &str) -> Result<Vec<u8>, String> {
        let hostport = self.base.trim_start_matches("https://");
        let address: std::net::SocketAddr = hostport
            .parse()
            .map_err(|_| "the Syncthing GUI address is not numeric".to_string())?;
        let stream = std::net::TcpStream::connect_timeout(&address, Duration::from_secs(10))
            .map_err(|e| format!("the Syncthing GUI did not answer on loopback: {}", e))?;
        stream
            .set_read_timeout(Some(Duration::from_secs(10)))
            .map_err(|e| format!("could not configure the Syncthing GUI connection: {}", e))?;
        stream
            .set_write_timeout(Some(Duration::from_secs(10)))
            .map_err(|e| format!("could not configure the Syncthing GUI connection: {}", e))?;
        self.exchange_tls(stream, path)
    }

    fn exchange_tls<S: std::io::Read + std::io::Write>(
        &self,
        mut stream: S,
        path: &str,
    ) -> Result<Vec<u8>, String> {
        use std::io::Write;
        let leaf = match pinned_leaf_der(&self.config_dir)? {
            Some(leaf) => leaf,
            None => {
                return Err(
                    "the Syncthing GUI uses TLS but its certificate is missing from the configuration directory".into(),
                )
            }
        };
        let provider = rustls::crypto::ring::default_provider();
        let verifier = PinnedLeafVerifier {
            leaf,
            algorithms: provider.signature_verification_algorithms,
        };
        let config = rustls::ClientConfig::builder_with_provider(provider.into())
            .with_safe_default_protocol_versions()
            .map_err(|e| e.to_string())?
            .dangerous()
            .with_custom_certificate_verifier(std::sync::Arc::new(verifier))
            .with_no_client_auth();
        let server_name = match rustls::pki_types::ServerName::try_from("localhost") {
            Ok(n) => n.to_owned(),
            Err(_) => return Err("invalid server name".into()),
        };
        let mut conn = rustls::ClientConnection::new(std::sync::Arc::new(config), server_name)
            .map_err(|e| format!("TLS setup failed: {}", e))?;
        while conn.is_handshaking() {
            conn.complete_io(&mut stream)
                .map_err(|e| format!("the Syncthing GUI TLS handshake failed: {}", e))?;
        }
        let mut tls = rustls::StreamOwned::new(conn, stream);
        let request = format!(
            "GET {} HTTP/1.1\r\nHost: localhost\r\nX-API-Key: {}\r\nConnection: close\r\n\r\n",
            path, self.api_key
        );
        tls.write_all(request.as_bytes())
            .map_err(|e| format!("the Syncthing GUI did not answer on loopback: {}", e))?;
        let mut raw = Vec::new();
        let mut buf = [0u8; 16384];
        loop {
            match tls.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    raw.extend_from_slice(&buf[..n]);
                    if raw.len() > MAX_RESPONSE {
                        return Err("the Syncthing GUI response is unreasonably large".into());
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
                Err(e) => {
                    return Err(format!("could not read the Syncthing GUI response: {}", e));
                }
            }
        }
        parse_raw_http(&raw)
    }
}

struct PinnedLeafVerifier {
    leaf: Vec<u8>,
    algorithms: rustls::crypto::WebPkiSupportedAlgorithms,
}

impl rustls::client::danger::ServerCertVerifier for PinnedLeafVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &rustls::pki_types::CertificateDer<'_>,
        _intermediates: &[rustls::pki_types::CertificateDer<'_>],
        _server_name: &rustls::pki_types::ServerName<'_>,
        _ocsp_response: &[u8],
        _now: rustls::pki_types::UnixTime,
    ) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
        if end_entity.as_ref() == self.leaf.as_slice() {
            Ok(rustls::client::danger::ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::General(
                "the Syncthing GUI presented a different certificate than the one in its configuration directory".into(),
            ))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &rustls::pki_types::CertificateDer<'_>,
        dss: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(message, cert, dss, &self.algorithms)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &rustls::pki_types::CertificateDer<'_>,
        dss: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(message, cert, dss, &self.algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        self.algorithms.supported_schemes()
    }
}

impl std::fmt::Debug for PinnedLeafVerifier {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("PinnedLeafVerifier")
    }
}

pub fn pinned_leaf_der(config_dir: &Path) -> Result<Option<Vec<u8>>, String> {
    let cert_path = config_dir.join("https-cert.pem");
    let data = match std::fs::read(&cert_path) {
        Ok(d) => d,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => {
            return Err(format!(
                "could not read the Syncthing GUI certificate: {}",
                e
            ))
        }
    };
    let mut cursor = std::io::Cursor::new(data);
    let certs: Vec<_> = rustls_pemfile::certs(&mut cursor)
        .filter_map(|c| c.ok())
        .collect();
    match certs.first() {
        Some(cert) => Ok(Some(cert.as_ref().to_vec())),
        None => Err(format!(
            "the Syncthing GUI certificate {} is not valid PEM",
            cert_path.display()
        )),
    }
}

fn parse_raw_http(raw: &[u8]) -> Result<Vec<u8>, String> {
    let split = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or("the Syncthing GUI response is not a complete HTTP message")?;
    let head = std::str::from_utf8(&raw[..split])
        .map_err(|_| "the Syncthing GUI response headers are not valid text")?;
    let mut lines = head.split("\r\n");
    let status_line = lines.next().unwrap_or("");
    if !status_line.starts_with("HTTP/") {
        return Err("the Syncthing GUI response is not a complete HTTP message".into());
    }
    let status_code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .ok_or("the Syncthing GUI response has no valid status code")?;
    let mut chunked = false;
    let mut content_length: Option<usize> = None;
    for line in lines {
        let (name, value) = match line.split_once(':') {
            Some(pair) => pair,
            None => continue,
        };
        if name.trim().eq_ignore_ascii_case("transfer-encoding")
            && value.trim().eq_ignore_ascii_case("chunked")
        {
            chunked = true;
        }
        if name.trim().eq_ignore_ascii_case("content-length") {
            let parsed: usize = value
                .trim()
                .parse()
                .map_err(|_| "the Syncthing GUI response has an invalid content length")?;
            if let Some(existing) = content_length {
                if existing != parsed {
                    return Err("the Syncthing GUI response has conflicting content lengths".into());
                }
            }
            content_length = Some(parsed);
        }
    }
    let body_raw = &raw[split + 4..];
    let body = if chunked {
        decode_chunked(body_raw)?
    } else if let Some(expected) = content_length {
        if body_raw.len() != expected {
            return Err("the Syncthing GUI response body is incomplete".into());
        }
        body_raw.to_vec()
    } else {
        return Err("the Syncthing GUI response is not explicitly framed".into());
    };
    if !(200..300).contains(&status_code) {
        return Err(format!("the Syncthing GUI answered status {}", status_code));
    }
    Ok(body)
}

fn decode_chunked(raw: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    loop {
        let rest = raw
            .get(pos..)
            .ok_or("the Syncthing GUI response has truncated chunk framing")?;
        let line_end = rest
            .windows(2)
            .position(|w| w == b"\r\n")
            .ok_or("the Syncthing GUI response has truncated chunk framing")?;
        let size_text = std::str::from_utf8(&rest[..line_end])
            .map_err(|_| "the Syncthing GUI response has a malformed chunk size")?;
        let size = usize::from_str_radix(size_text.split(';').next().unwrap_or("").trim(), 16)
            .map_err(|_| "the Syncthing GUI response has a malformed chunk size")?;
        pos += line_end + 2;
        let rest = raw
            .get(pos..)
            .ok_or("the Syncthing GUI response has truncated chunk framing")?;
        if size == 0 {
            let mut cursor = rest;
            loop {
                let end = cursor
                    .windows(2)
                    .position(|w| w == b"\r\n")
                    .ok_or("the Syncthing GUI response has a truncated chunk terminator")?;
                if end == 0 {
                    return Ok(out);
                }
                cursor = cursor
                    .get(end + 2..)
                    .ok_or("the Syncthing GUI response has a truncated chunk terminator")?;
            }
        }
        let chunk = rest
            .get(..size)
            .ok_or("the Syncthing GUI response has a truncated chunk")?;
        let terminator = rest
            .get(size..)
            .and_then(|s| s.strip_prefix(b"\r\n"))
            .ok_or("the Syncthing GUI response has malformed chunk framing")?;
        out.extend_from_slice(chunk);
        let _ = terminator;
        pos += size + 2;
    }
}

fn all_users_service(path: PathBuf, eligible: bool) -> Result<PathBuf, String> {
    #[cfg(target_os = "windows")]
    if let Some(service) = env_dir("ProgramData")
        .map(|d| d.join("Syncthing").join("config.xml"))
        .filter(|p| eligible && std::fs::File::open(p).is_ok())
    {
        if path.is_file() {
            return Err(format!(
                "both your Syncthing profile {} and the all-users service profile {} exist and neither is running as you; set STHOMEDIR to the folder of the one to use",
                path.display(),
                service.display()
            ));
        }
        return Ok(service);
    }
    let _ = eligible;
    Ok(path)
}

pub fn open_local_syncthing() -> Result<RestClient, String> {
    use crate::runtime::Instance;
    let candidates = syncthing_binary_candidates();
    let binaries = find_binaries(&candidates);
    if binaries.is_empty() {
        return Err(format!(
            "Syncthing is not installed or not on PATH: no executable found (tried {:?})\nInstall it from https://syncthing.net/downloads/ first",
            candidates
        ));
    }
    let (binary, running) = crate::runtime::select(&binaries)?;
    let explicit = ["STHOMEDIR", "STCONFDIR"]
        .iter()
        .any(|v| std::env::var_os(v).is_some_and(|x| !x.is_empty()));
    let custom = match running.as_slice() {
        [only] if !explicit => only.config.clone(),
        _ => None,
    };
    let (path, matching): (PathBuf, Vec<&Instance>) = match custom {
        Some(path) => (path, running.iter().collect()),
        None => {
            let eligible = !explicit && running.is_empty();
            let path = all_users_service(syncthing_config_path(&binary)?, eligible)?;
            let matching = running
                .iter()
                .filter(|i| i.config.as_ref().map_or(true, |c| *c == path))
                .collect();
            (path, matching)
        }
    };
    if matching.len() > 1 {
        return Err(
            "several running Syncthing instances use this profile with different GUI addresses; stop the extra one first".into(),
        );
    }
    let flag = matching.first().and_then(|i| i.gui_address.clone());
    let caller = std::env::var("STGUIADDRESS").ok();
    let gui_override = flag.or(caller).filter(|g| !g.is_empty());
    let client = new_rest_client(&load_gui_config(&path, gui_override.as_deref())?)?;
    if matching.is_empty() && !running.is_empty() {
        return Err(format!(
            "Syncthing is running with a different profile than {}; set STHOMEDIR to the folder of the running profile",
            path.display()
        ));
    }
    if matching.iter().any(|i| i.config.is_none()) {
        let data = client.get("/rest/system/paths")?;
        let paths: serde_json::Value = serde_json::from_slice(&data).map_err(|e| {
            format!(
                "the Syncthing GUI returned an unexpected paths response: {}",
                e
            )
        })?;
        let actual = paths
            .get("config")
            .and_then(|v| v.as_str())
            .filter(|c| !c.is_empty())
            .ok_or("the Syncthing GUI did not report its configuration path")?;
        if crate::runtime::canonical(PathBuf::from(actual)) != path {
            return Err(format!(
                "Syncthing is running with a different profile than {}; set STHOMEDIR to the folder of the running profile",
                path.display()
            ));
        }
    }
    Ok(client)
}
