use crate::http_keepalive::{read_keepalive_http, KeepAliveErr};
use std::collections::HashMap;
use std::fmt::Write as _;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex, OnceLock};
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

fn find_binary_uncached(candidates: &[String]) -> Result<String, String> {
    let mut tried = Vec::new();
    for candidate in candidates {
        if candidate.contains('/') || candidate.contains('\\') {
            if looks_executable(Path::new(candidate)) {
                return Ok(candidate.clone());
            }
        } else {
            let path_var = std::env::var("PATH").unwrap_or_default();
            for dir in path_var.split(if cfg!(windows) { ';' } else { ':' }) {
                let probe = Path::new(dir).join(candidate);
                if looks_executable(&probe) {
                    return Ok(probe.to_string_lossy().into_owned());
                }
            }
        }
        tried.push(candidate.clone());
    }
    Err(format!("no executable found (tried {})", tried.join(", ")))
}

pub fn find_binary(candidates: &[String]) -> Result<String, String> {
    static CACHE: OnceLock<Mutex<HashMap<(Vec<String>, String), String>>> = OnceLock::new();
    let path_var = std::env::var("PATH").unwrap_or_default();
    let key = (candidates.to_vec(), path_var);
    {
        let guard = CACHE.get_or_init(|| Mutex::new(HashMap::new())).lock().unwrap();
        if let Some(hit) = guard.get(&key) {
            if looks_executable(Path::new(hit)) {
                return Ok(hit.clone());
            }
        }
    }
    let found = find_binary_uncached(candidates)?;
    let mut guard = CACHE.get_or_init(|| Mutex::new(HashMap::new())).lock().unwrap();
    guard.insert(key, found.clone());
    Ok(found)
}

const CONFIG_ENV_KEYS: [&str; 6] = ["STCONFDIR", "STHOMEDIR", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "ROOSYNC_ENGINE", "HOME"];

fn config_env_snapshot() -> Vec<Option<String>> {
    CONFIG_ENV_KEYS.iter().map(|k| std::env::var(k).ok()).collect()
}

fn syncthing_config_path_uncached() -> Result<String, String> {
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

static CONFIG_PATH_CACHE: OnceLock<Mutex<Option<(Vec<Option<String>>, String)>>> = OnceLock::new();

pub fn syncthing_config_path() -> Result<String, String> {
    let env = config_env_snapshot();
    {
        let guard = CONFIG_PATH_CACHE.get_or_init(|| Mutex::new(None)).lock().unwrap();
        if let Some((cached_env, path)) = &*guard {
            if *cached_env == env {
                return Ok(path.clone());
            }
        }
    }
    let path = syncthing_config_path_uncached()?;
    let mut guard = CONFIG_PATH_CACHE.get_or_init(|| Mutex::new(None)).lock().unwrap();
    *guard = Some((env, path.clone()));
    Ok(path)
}


pub fn local_device_id_from_config() -> Option<String> {
    let path = syncthing_config_path().ok()?;
    let cert_path = Path::new(&path).parent()?.join("cert.pem");
    let mut data = std::io::BufReader::new(std::fs::File::open(cert_path).ok()?);
    let der = rustls_pemfile::certs(&mut data).next()?.ok()?;
    use sha2::Digest;
    let digest = sha2::Sha256::digest(der.as_ref());
    let mut sum = [0u8; 32];
    sum.copy_from_slice(&digest);
    Some(crate::invite::device_id_from_sha256(&sum))
}

#[derive(Debug, Clone)]
pub struct GuiConfig {
    pub address: String,
    pub api_key: String,
    pub tls: bool,
    pub config_dir: PathBuf,
}

fn parse_gui_config(data: &str, path: &str) -> Result<GuiConfig, String> {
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

static GUI_CONFIG_CACHE: OnceLock<Mutex<HashMap<String, (Option<std::time::SystemTime>, u64, GuiConfig)>>> = OnceLock::new();

pub fn load_gui_config(path: &str) -> Result<GuiConfig, String> {
    let meta = std::fs::metadata(path).map_err(|e| format!("could not read the Syncthing configuration: {}", e))?;
    let mtime = meta.modified().ok();
    let len = meta.len();
    {
        let guard = GUI_CONFIG_CACHE.get_or_init(|| Mutex::new(HashMap::new())).lock().unwrap();
        if let Some((cached_mtime, cached_len, config)) = guard.get(path) {
            if *cached_mtime == mtime && *cached_len == len {
                return Ok(config.clone());
            }
        }
    }
    let data = std::fs::read_to_string(path).map_err(|e| format!("could not read the Syncthing configuration: {}", e))?;
    let config = parse_gui_config(&data, path)?;
    let mut guard = GUI_CONFIG_CACHE.get_or_init(|| Mutex::new(HashMap::new())).lock().unwrap();
    guard.insert(path.to_string(), (mtime, len, config.clone()));
    Ok(config)
}

type ClientCacheEntry = ((String, String, bool, PathBuf), Arc<RestClient>);

static CLIENT_CACHE: OnceLock<Mutex<HashMap<String, ClientCacheEntry>>> = OnceLock::new();

pub fn invalidate_config_cache() {
    if let Some(lock) = CONFIG_PATH_CACHE.get() {
        *lock.lock().unwrap() = None;
    }
    if let Some(lock) = GUI_CONFIG_CACHE.get() {
        lock.lock().unwrap().clear();
    }
    if let Some(lock) = CLIENT_CACHE.get() {
        lock.lock().unwrap().clear();
    }
}

pub fn open_cached_syncthing() -> Result<Arc<RestClient>, String> {
    let path = syncthing_config_path()?;
    let config = load_gui_config(&path)?;
    let sig = (config.address.clone(), config.api_key.clone(), config.tls, config.config_dir.clone());
    {
        let guard = CLIENT_CACHE.get_or_init(|| Mutex::new(HashMap::new())).lock().unwrap();
        if let Some((cached_sig, client)) = guard.get(&path) {
            if *cached_sig == sig {
                return Ok(client.clone());
            }
        }
    }
    let client = Arc::new(new_rest_client(&config)?);
    let mut guard = CLIENT_CACHE.get_or_init(|| Mutex::new(HashMap::new())).lock().unwrap();
    guard.insert(path, (sig, client.clone()));
    Ok(client)
}

struct PooledTlsStream {
    stream: rustls::StreamOwned<rustls::ClientConnection, std::net::TcpStream>,
    last_used: std::time::Instant,
    gen: u64,
}

fn build_agent(timeout_secs: u64) -> ureq::Agent {
    ureq::Agent::config_builder()
        .proxy(None)
        .max_redirects(0)
        .timeout_global(Some(Duration::from_secs(timeout_secs)))
        .http_status_as_error(false)
        .build()
        .into()
}

pub struct RestClient {
    pub base: String,
    pub api_key: String,
    pub config_dir: PathBuf,
    pub unix_socket: Option<String>,
    agent: ureq::Agent,
    long_poll_agent: ureq::Agent,
    tls_cache: Mutex<Option<(Vec<u8>, Arc<rustls::ClientConfig>, u64)>>,
    tls_pool: Mutex<Option<PooledTlsStream>>,
    tls_gen: std::sync::atomic::AtomicU64,
}

pub fn new_rest_client(config: &GuiConfig) -> Result<RestClient, String> {
    let agent = build_agent(10);
    let long_poll_agent = build_agent(35);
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
            agent,
            long_poll_agent,
            tls_cache: Mutex::new(None),
            tls_pool: Mutex::new(None),
            tls_gen: std::sync::atomic::AtomicU64::new(0),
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
        agent,
        long_poll_agent,
        tls_cache: Mutex::new(None),
        tls_pool: Mutex::new(None),
        tls_gen: std::sync::atomic::AtomicU64::new(0),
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

    pub fn do_request_timeout(&self, method: &str, path: &str, body: Option<&[u8]>, timeout: Duration) -> Result<Vec<u8>, String> {
        match self.do_full_timeout(method, path, body, timeout) {
            RestOutcome::Ok(data) => Ok(data),
            RestOutcome::Status(err) => Err(err.to_string()),
            RestOutcome::Failed(err) => Err(err),
        }
    }

    pub fn do_full(&self, method: &str, path: &str, body: Option<&[u8]>) -> RestOutcome {
        self.do_full_timeout(method, path, body, Duration::from_secs(10))
    }

    fn do_full_timeout(&self, method: &str, path: &str, body: Option<&[u8]>, timeout: Duration) -> RestOutcome {
        if let Some(socket) = &self.unix_socket {
            return self.do_unix(socket, method, path, body, timeout);
        }
        if self.base.starts_with("https://") {
            if std::env::var("ROOSYNC_TLS_DEBUG").is_ok() {
                eprintln!("routing through pinned tls: {}", self.base);
            }
            return self.do_tls(method, path, body, timeout);
        }
        if std::env::var("ROOSYNC_TLS_DEBUG").is_ok() {
            eprintln!("routing plain: {}", self.base);
        }
        let url = format!("{}{}", self.base, path);
        let agent = if timeout > Duration::from_secs(10) { &self.long_poll_agent } else { &self.agent };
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
                let code = response.status().as_u16();
                let mut data = Vec::new();
                match response.body_mut().as_reader().take(8 << 20).read_to_end(&mut data) {
                    Ok(_) => {
                        if (200..300).contains(&code) {
                            RestOutcome::Ok(data)
                        } else {
                            RestOutcome::Status(RestStatusError {
                                status_code: code,
                                status: code.to_string(),
                                body: String::from_utf8_lossy(&data).trim().to_string(),
                            })
                        }
                    }
                    Err(e) => RestOutcome::Failed(format!("could not read the Syncthing GUI response: {}", e)),
                }
            }
            Err(e) => RestOutcome::Failed(format!("the Syncthing GUI did not answer on loopback: {}", e)),
        }
    }

    #[cfg(unix)]
    fn do_unix(&self, socket: &str, method: &str, path: &str, body: Option<&[u8]>, timeout: Duration) -> RestOutcome {
        use std::io::Write;
        use std::os::unix::net::UnixStream;
        let stream = UnixStream::connect(socket);
        let mut stream = match stream {
            Ok(s) => s,
            Err(e) => return RestOutcome::Failed(format!("the Syncthing GUI did not answer on loopback: {}", e)),
        };
        let _ = stream.set_read_timeout(Some(timeout));
        let _ = stream.set_write_timeout(Some(timeout));
        if self.base.starts_with("https://") {
            return self.exchange_tls(stream, method, path, body);
        }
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
    fn do_unix(&self, _socket: &str, _method: &str, _path: &str, _body: Option<&[u8]>, _timeout: Duration) -> RestOutcome {
        RestOutcome::Failed("unix sockets are not supported on this platform".into())
    }
}

#[derive(Debug)]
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
        if std::env::var("ROOSYNC_TLS_DEBUG").is_ok() {
            eprintln!("pinned-leaf-verify: presented {} bytes, pinned {} bytes, equal={}", end_entity.as_ref().len(), self.leaf.len(), end_entity.as_ref() == self.leaf.as_slice());
        }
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

pub fn pinned_leaf_der(config_dir: &Path) -> Result<Option<Vec<u8>>, String> {
    let cert_path = config_dir.join("https-cert.pem");
    let data = match std::fs::read(&cert_path) {
        Ok(d) => d,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("could not read the Syncthing GUI certificate: {}", e)),
    };
    let mut cursor = std::io::Cursor::new(data);
    let certs: Vec<_> = rustls_pemfile::certs(&mut cursor).filter_map(|c| c.ok()).collect();
    match certs.first() {
        Some(cert) => Ok(Some(cert.as_ref().to_vec())),
        None => Err(format!("the Syncthing GUI certificate {} is not valid PEM", cert_path.display())),
    }
}

impl RestClient {
    fn invalidate_tls_cache(&self) {
        let mut guard = self.tls_cache.lock().unwrap();
        let mut pool = self.tls_pool.lock().unwrap();
        self.tls_gen.fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        *pool = None;
        *guard = None;
    }

    fn tls_config(&self) -> Result<(Arc<rustls::ClientConfig>, u64), String> {
        let cert_path = self.config_dir.join("https-cert.pem");
        let cert_bytes = match std::fs::read(&cert_path) {
            Ok(data) => data,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                self.invalidate_tls_cache();
                return Err("the Syncthing GUI uses TLS but its certificate is missing from the configuration directory".into());
            }
            Err(e) => {
                self.invalidate_tls_cache();
                return Err(format!("could not read the Syncthing GUI certificate: {}", e));
            }
        };
        {
            let guard = self.tls_cache.lock().unwrap();
            if let Some((cached_bytes, config, cached_gen)) = &*guard {
                if *cached_bytes == cert_bytes {
                    return Ok((config.clone(), *cached_gen));
                }
            }
        }
        let mut cursor = std::io::Cursor::new(&cert_bytes);
        let certs: Vec<_> = rustls_pemfile::certs(&mut cursor).filter_map(|c| c.ok()).collect();
        let leaf = match certs.first() {
            Some(cert) => cert.as_ref().to_vec(),
            None => {
                self.invalidate_tls_cache();
                return Err(format!("the Syncthing GUI certificate {} is not valid PEM", cert_path.display()));
            }
        };
        let provider = rustls::crypto::ring::default_provider();
        let verifier = PinnedLeafVerifier { leaf, algorithms: provider.signature_verification_algorithms };
        let config = rustls::ClientConfig::builder_with_provider(provider.into())
            .with_safe_default_protocol_versions()
            .map_err(|e| e.to_string())?
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(verifier))
            .with_no_client_auth();
        let shared = Arc::new(config);
        let mut guard = self.tls_cache.lock().unwrap();
        let mut pool = self.tls_pool.lock().unwrap();
        let gen = self.tls_gen.fetch_add(1, std::sync::atomic::Ordering::AcqRel) + 1;
        *pool = None;
        *guard = Some((cert_bytes, shared.clone(), gen));
        Ok((shared, gen))
    }

    fn return_tls_to_pool(
        &self,
        stream: rustls::StreamOwned<rustls::ClientConnection, std::net::TcpStream>,
        gen: u64,
    ) {
        let mut pool = self.tls_pool.lock().unwrap();
        if self.tls_gen.load(std::sync::atomic::Ordering::Acquire) == gen {
            *pool = Some(PooledTlsStream {
                stream,
                last_used: std::time::Instant::now(),
                gen,
            });
        }
    }

    fn connect_tls(&self, timeout: Duration) -> Result<(rustls::StreamOwned<rustls::ClientConnection, std::net::TcpStream>, u64), String> {
        let hostport = self.base.trim_start_matches("https://");
        let mut stream = std::net::TcpStream::connect(hostport)
            .map_err(|e| format!("the Syncthing GUI did not answer on loopback: {}", e))?;
        let _ = stream.set_nodelay(true);
        let _ = stream.set_read_timeout(Some(timeout));
        let _ = stream.set_write_timeout(Some(timeout));
        let (config, gen) = self.tls_config()?;
        let server_name = rustls::pki_types::ServerName::try_from("localhost")
            .map_err(|_| "invalid server name".to_string())?
            .to_owned();
        let mut conn = rustls::ClientConnection::new(config, server_name)
            .map_err(|e| format!("TLS setup failed: {}", e))?;
        while conn.is_handshaking() {
            conn.complete_io(&mut stream)
                .map_err(|e| format!("the Syncthing GUI TLS handshake failed: {}", e))?;
        }
        Ok((rustls::StreamOwned::new(conn, stream), gen))
    }

    fn pool_can_checkout(method: &str, entry_gen: u64, current_gen: u64, age: Duration) -> bool {
        (method == "GET" || method == "HEAD") && entry_gen == current_gen && age < Duration::from_secs(25)
    }

    fn pool_can_retry(method: &str, err: &KeepAliveErr) -> bool {
        (method == "GET" || method == "HEAD")
            && matches!(err, KeepAliveErr::StaleBeforeResponse | KeepAliveErr::WriteFailed)
    }

    fn do_tls(&self, method: &str, path: &str, body: Option<&[u8]>, timeout: Duration) -> RestOutcome {
        if timeout > Duration::from_secs(10) {
            let hostport = self.base.trim_start_matches("https://").to_string();
            let stream = match std::net::TcpStream::connect(&hostport) {
                Ok(s) => s,
                Err(e) => return RestOutcome::Failed(format!("the Syncthing GUI did not answer on loopback: {}", e)),
            };
            let _ = stream.set_nodelay(true);
            let _ = stream.set_read_timeout(Some(timeout));
            let _ = stream.set_write_timeout(Some(timeout));
            return self.exchange_tls(stream, method, path, body);
        }
        let (_, current_gen) = match self.tls_config() {
            Ok(v) => v,
            Err(e) => return RestOutcome::Failed(e),
        };
        let pooled = if method == "GET" || method == "HEAD" {
            let mut guard = self.tls_pool.lock().unwrap();
            match guard.take() {
                Some(entry) if Self::pool_can_checkout(method, entry.gen, current_gen, entry.last_used.elapsed()) => Some(entry),
                _ => None,
            }
        } else {
            None
        };
        if let Some(mut entry) = pooled {
            let _ = entry.stream.sock.set_read_timeout(Some(timeout));
            let _ = entry.stream.sock.set_write_timeout(Some(timeout));
            match self.exchange_keepalive(&mut entry.stream, method, path, body) {
                Ok((outcome, reusable)) => {
                    if reusable {
                        self.return_tls_to_pool(entry.stream, entry.gen);
                    }
                    return outcome;
                }
                Err(ref err) if Self::pool_can_retry(method, err) => {}
                Err(KeepAliveErr::Other(msg)) => return RestOutcome::Failed(msg),
                Err(_) => return RestOutcome::Failed("the Syncthing GUI did not answer on loopback".into()),
            }
        }
        let (mut tls, conn_gen) = match self.connect_tls(timeout) {
            Ok(v) => v,
            Err(e) => return RestOutcome::Failed(e),
        };
        match self.exchange_keepalive(&mut tls, method, path, body) {
            Ok((outcome, reusable)) => {
                if reusable {
                    self.return_tls_to_pool(tls, conn_gen);
                }
                outcome
            }
            Err(KeepAliveErr::WriteFailed) | Err(KeepAliveErr::StaleBeforeResponse) => {
                RestOutcome::Failed("the Syncthing GUI did not answer on loopback".into())
            }
            Err(KeepAliveErr::Other(msg)) => RestOutcome::Failed(msg),
        }
    }

    fn exchange_keepalive<S: std::io::Read + std::io::Write>(
        &self,
        tls: &mut rustls::StreamOwned<rustls::ClientConnection, S>,
        method: &str,
        path: &str,
        body: Option<&[u8]>,
    ) -> Result<(RestOutcome, bool), KeepAliveErr> {
        use std::io::Write;
        let mut request = format!(
            "{} {} HTTP/1.1\r\nHost: localhost\r\nX-API-Key: {}\r\nConnection: keep-alive\r\n",
            method, path, self.api_key
        );
        if let Some(data) = body {
            let _ = write!(request, "Content-Type: application/json\r\nContent-Length: {}\r\n", data.len());
        }
        request.push_str("\r\n");
        if tls.write_all(request.as_bytes()).is_err() {
            return Err(KeepAliveErr::WriteFailed);
        }
        if let Some(data) = body {
            if tls.write_all(data).is_err() {
                return Err(KeepAliveErr::WriteFailed);
            }
        }
        if tls.flush().is_err() {
            return Err(KeepAliveErr::WriteFailed);
        }
        read_keepalive_http(tls, method)
    }

    fn exchange_tls<S: std::io::Read + std::io::Write>(&self, mut stream: S, method: &str, path: &str, body: Option<&[u8]>) -> RestOutcome {
        use std::io::Write;
        let (config, _) = match self.tls_config() {
            Ok(c) => c,
            Err(e) => return RestOutcome::Failed(e),
        };
        let server_name = match rustls::pki_types::ServerName::try_from("localhost") {
            Ok(n) => n.to_owned(),
            Err(_) => return RestOutcome::Failed("invalid server name".into()),
        };
        let conn = rustls::ClientConnection::new(config, server_name);
        let mut conn = match conn {
            Ok(c) => c,
            Err(e) => return RestOutcome::Failed(format!("TLS setup failed: {}", e)),
        };
        while conn.is_handshaking() {
            match conn.complete_io(&mut stream) {
                Ok(_) => {}
                Err(e) => return RestOutcome::Failed(format!("the Syncthing GUI TLS handshake failed: {}", e)),
            }
        }
        let mut tls = rustls::StreamOwned::new(conn, stream);
        let mut request = format!(
            "{} {} HTTP/1.1\r\nHost: localhost\r\nX-API-Key: {}\r\nConnection: close\r\n",
            method, path, self.api_key
        );
        if let Some(data) = body {
            let _ = write!(request, "Content-Type: application/json\r\nContent-Length: {}\r\n", data.len());
        }
        request.push_str("\r\n");
        if tls.write_all(request.as_bytes()).is_err() {
            return RestOutcome::Failed("the Syncthing GUI did not answer on loopback".into());
        }
        if let Some(data) = body {
            if tls.write_all(data).is_err() {
                return RestOutcome::Failed("the Syncthing GUI did not answer on loopback".into());
            }
        }
        let mut raw = Vec::new();
        let mut buf = [0u8; 16384];
        loop {
            match tls.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    raw.extend_from_slice(&buf[..n]);
                    if raw.len() > 8 << 20 {
                        return RestOutcome::Failed("the Syncthing GUI response is unreasonably large".into());
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                Err(e) => {
                    if raw.is_empty() {
                        return RestOutcome::Failed(format!("could not read the Syncthing GUI response: {}", e));
                    }
                    break;
                }
            }
        }
        parse_raw_http(&raw)
    }
}

fn parse_raw_http(raw: &[u8]) -> RestOutcome {
    let split = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .map(|pos| pos + 4);
    let (head_bytes, body) = match split {
        Some(at) => (&raw[..at - 4], &raw[at..]),
        None => (raw, &[][..]),
    };
    let head = String::from_utf8_lossy(head_bytes);
    let status_code = head
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);
    let status = head.lines().next().unwrap_or("").to_string();
    let chunked = head.to_ascii_lowercase().contains("transfer-encoding: chunked");
    let body = if chunked { decode_chunked(body) } else { body.to_vec() };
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

fn ping_engine(client: &RestClient) -> bool {
    match client.do_full("GET", "/rest/roosync/v1/ping", None) {
        RestOutcome::Ok(_) => return true,
        RestOutcome::Status(err) if err.status_code == 404 => {}
        RestOutcome::Status(_) => return false,
        RestOutcome::Failed(_) => return false,
    }
    matches!(client.do_full("GET", "/rest/system/ping", None), RestOutcome::Ok(_))
}

pub fn rest_alive(config: &GuiConfig) -> bool {
    let client = match new_rest_client(config) {
        Ok(c) => c,
        Err(_) => return false,
    };
    ping_engine(&client)
}

pub fn rest_reachable_now(client: &RestClient) -> bool {
    ping_engine(client)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tls_pool_rotation_and_retry_orders() {
        for method in ["GET", "HEAD", "POST", "PATCH", "PUT", "DELETE"] {
            let safe = method == "GET" || method == "HEAD";
            assert_eq!(RestClient::pool_can_checkout(method, 1, 1, Duration::from_secs(1)), safe);
            assert!(!RestClient::pool_can_checkout(method, 1, 2, Duration::from_secs(1)));
            assert!(!RestClient::pool_can_checkout(method, 1, 1, Duration::from_secs(30)));
            assert_eq!(RestClient::pool_can_retry(method, &KeepAliveErr::StaleBeforeResponse), safe);
            assert_eq!(RestClient::pool_can_retry(method, &KeepAliveErr::WriteFailed), safe);
            assert!(!RestClient::pool_can_retry(method, &KeepAliveErr::Other("err".into())));
        }

        let dir = std::env::temp_dir().join(format!("roosync-tls-orders-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let client = new_rest_client(&GuiConfig {
            address: "127.0.0.1:8384".into(),
            api_key: "k".into(),
            tls: true,
            config_dir: dir.clone(),
        })
        .unwrap();
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let dummy_cfg = Arc::new(
            rustls::ClientConfig::builder_with_provider(rustls::crypto::ring::default_provider().into())
                .with_safe_default_protocol_versions()
                .unwrap()
                .dangerous()
                .with_custom_certificate_verifier(Arc::new(PinnedLeafVerifier {
                    leaf: vec![1, 2, 3],
                    algorithms: rustls::crypto::ring::default_provider().signature_verification_algorithms,
                }))
                .with_no_client_auth(),
        );
        let mk_stream = || {
            let sock = std::net::TcpStream::connect(addr).unwrap();
            let server_name = rustls::pki_types::ServerName::try_from("localhost").unwrap().to_owned();
            let conn = rustls::ClientConnection::new(dummy_cfg.clone(), server_name).unwrap();
            rustls::StreamOwned::new(conn, sock)
        };
        for rotate_before_return in [false, true] {
            let g0 = client.tls_gen.load(std::sync::atomic::Ordering::Acquire);
            if rotate_before_return {
                client.invalidate_tls_cache();
                client.return_tls_to_pool(mk_stream(), g0);
            } else {
                client.return_tls_to_pool(mk_stream(), g0);
                client.invalidate_tls_cache();
            }
            assert!(client.tls_pool.lock().unwrap().is_none());
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
