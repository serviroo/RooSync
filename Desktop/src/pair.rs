use serde::Deserialize;
use std::collections::HashMap;
use std::net::IpAddr;
use unicode_normalization::UnicodeNormalization;

#[derive(Deserialize, Default)]
pub struct SystemStatus {
    #[serde(rename = "myID", default)]
    pub my_id: String,
    #[serde(rename = "connectionServiceStatus", default)]
    pub connection_service_status: HashMap<String, ListenerStatus>,
}

#[derive(Deserialize, Default, Clone)]
pub struct ListenerStatus {
    #[serde(default)]
    pub error: Option<String>,
    #[serde(rename = "lanAddresses", default)]
    pub lan_addresses: Vec<String>,
}

pub fn get_system_status(client: &crate::syncconfig::RestClient) -> Result<SystemStatus, String> {
    let data = client.do_request("GET", "/rest/system/status", None)?;
    serde_json::from_slice(&data).map_err(|e| format!("the Syncthing GUI returned an unexpected system status: {}", e))
}

fn bound_port(lan_addresses: &[String], _host: &IpAddr) -> u16 {
    let mut port: u16 = 0;
    for entry in lan_addresses {
        let rest = entry.splitn(2, "://").nth(1).unwrap_or(entry);
        let port_text = if rest.starts_with('[') {
            rest.rsplit_once(':').map(|(_, p)| p).unwrap_or("")
        } else {
            rest.rsplit_once(':').map(|(_, p)| p).unwrap_or("")
        };
        let parsed: u32 = match port_text.parse() {
            Ok(p) => p,
            Err(_) => continue,
        };
        if !(1..=65535).contains(&parsed) {
            continue;
        }
        if port == 0 {
            port = parsed as u16;
            continue;
        }
        if port != parsed as u16 {
            return 0;
        }
    }
    port
}

pub fn bound_endpoint(hosts: &[IpAddr], services: &HashMap<String, ListenerStatus>) -> Result<(IpAddr, u16), String> {
    if hosts.is_empty() {
        return Err("no tailnet addresses to match a listener against".into());
    }
    for host in hosts {
        let mut candidates: Vec<(u16, bool, String)> = Vec::new();
        for (listen, status) in services {
            if let Some(err) = &status.error {
                if !err.is_empty() {
                    continue;
                }
            }
            let (scheme, rest) = match listen.split_once("://") {
                Some(parts) => parts,
                None => continue,
            };
            if scheme != "tcp" && scheme != "tcp4" && scheme != "tcp6" {
                continue;
            }
            if scheme == "tcp4" && !host.is_ipv4() {
                continue;
            }
            if scheme == "tcp6" && !host.is_ipv6() {
                continue;
            }
            let mut bind_host = rest.to_string();
            if let Some(stripped) = rest.strip_prefix('[') {
                if let Some(end) = stripped.find(']') {
                    bind_host = stripped[..end].to_string();
                }
            } else if let Some(pos) = rest.rfind(':') {
                bind_host = rest[..pos].to_string();
            }
            let mut exact = false;
            let mut wildcard = false;
            if bind_host.is_empty() {
                wildcard = true;
            } else if let Ok(addr) = bind_host.parse::<IpAddr>() {
                exact = addr == *host;
                if addr.is_unspecified() && addr.is_ipv4() == host.is_ipv4() {
                    wildcard = true;
                }
                if addr.is_unspecified() && addr.is_ipv6() && host.is_ipv6() {
                    wildcard = true;
                }
            } else {
                continue;
            }
            if !exact && !wildcard {
                continue;
            }
            let port = bound_port(&status.lan_addresses, host);
            if port == 0 {
                continue;
            }
            candidates.push((port, exact, listen.clone()));
        }
        if candidates.is_empty() {
            continue;
        }
        candidates.sort_by(|a, b| b.1.cmp(&a.1).then(a.2.cmp(&b.2)));
        return Ok((*host, candidates[0].0));
    }
    Err("Syncthing has no healthy TCP listener on a wildcard or exact address compatible with the tailnet addresses; enable a TCP listener in the Syncthing connection settings first".into())
}

pub fn generate_invite() -> Result<crate::invite::Invite, String> {
    let client = crate::syncconfig::open_local_syncthing()?;
    let tailscale = crate::tailscale::tailscale_state()?;
    let tail_addrs = crate::tailscale::own_tailscale_addrs(&tailscale)?;
    let status = get_system_status(&client)?;
    let id = crate::invite::canonical_device_id(&status.my_id)
        .map_err(|e| format!("the local Syncthing device ID is not canonical: {}", e))?;
    let (addr, port) = bound_endpoint(&tail_addrs, &status.connection_service_status)?;
    Ok(crate::invite::Invite {
        id,
        endpoint_v4: Some(addr),
        endpoint_port: port,
        endpoint_is_v6: addr.is_ipv6(),
    })
}

#[derive(Clone, Debug)]
pub struct DeviceConfig {
    pub device_id: String,
    pub name: String,
    pub addresses: Vec<String>,
    pub allowed_networks: Vec<String>,
    pub untrusted: bool,
    pub raw: serde_json::Value,
}

pub fn device_config_path(id: &str) -> String {
    format!("/rest/config/devices/{}", id.replace('%', "%25"))
}

pub fn get_device_config(client: &crate::syncconfig::RestClient, canonical: &str) -> Result<DeviceConfig, String> {
    let data = client.do_request("GET", &device_config_path(canonical), None)?;
    let value: serde_json::Value = serde_json::from_slice(&data)
        .map_err(|_| "the Syncthing GUI returned an unexpected device entry".to_string())?;
    Ok(DeviceConfig {
        device_id: value.get("deviceID").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        name: value.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        addresses: value.get("addresses").and_then(|v| v.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default(),
        allowed_networks: value.get("allowedNetworks").and_then(|v| v.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default(),
        untrusted: value.get("untrusted").and_then(|v| v.as_bool()).unwrap_or(false),
        raw: value,
    })
}

pub fn refuse_self_invite(client: &crate::syncconfig::RestClient, invite: &crate::invite::Invite) -> Result<(), String> {
    let status = get_system_status(client)?;
    let local_id = crate::invite::canonical_device_id(&status.my_id)?;
    if invite.id == local_id {
        return Err("this invite belongs to this device itself; ask the other device to accept yours instead".into());
    }
    Ok(())
}

pub fn apply_invite(client: &crate::syncconfig::RestClient, invite: &crate::invite::Invite, allow_introducer: bool, allow_auto_accept: bool) -> Result<(), String> {
    refuse_self_invite(client, invite)?;
    let body = serde_json::json!({
        "invite": invite.url(),
        "allowIntroducer": allow_introducer,
        "allowAutoAccept": allow_auto_accept,
    });
    client.do_request("POST", "/rest/roosync/v1/device", Some(body.to_string().as_bytes()))?;
    verify_saved_endpoint(client, invite)
}

pub fn verify_saved_endpoint(client: &crate::syncconfig::RestClient, invite: &crate::invite::Invite) -> Result<(), String> {
    let saved = get_device_config(client, &invite.id)?;
    let endpoint = invite.address();
    if saved.addresses.len() != 1 || saved.addresses[0] != endpoint {
        return Err(format!("the saved device entry does not pin exactly the invited endpoint {}", endpoint));
    }
    let network = invite.network();
    if saved.allowed_networks.len() != 1 || saved.allowed_networks[0] != network {
        return Err(format!("the saved device entry does not carry exactly the invited network restriction {}", network));
    }
    Ok(())
}

pub fn discovery_endpoints(client: &crate::syncconfig::RestClient) -> std::collections::HashMap<std::net::IpAddr, std::net::SocketAddr> {
    let mut out = std::collections::HashMap::new();
    let data = match client.do_request("GET", "/rest/system/discovery", None) {
        Ok(d) => d,
        Err(_) => return out,
    };
    let discovered: serde_json::Value = match serde_json::from_slice(&data) {
        Ok(v) => v,
        Err(_) => return out,
    };
    let Some(obj) = discovered.as_object() else { return out };
    for (_, entry) in obj {
        if let Some(addrs) = entry.get("addresses").and_then(|v| v.as_array()) {
            for raw in addrs {
                let Some(raw) = raw.as_str() else { continue };
                let Some(hostport) = raw.strip_prefix("tcp://") else { continue };
                let Ok(parsed) = hostport.parse::<std::net::SocketAddr>() else { continue };
                if parsed.port() != 0 {
                    out.insert(parsed.ip(), parsed);
                }
            }
        }
    }
    out
}

pub fn tailnet_candidates(addrs: &[std::net::IpAddr], discovered: &std::collections::HashMap<std::net::IpAddr, std::net::SocketAddr>, port: u16, use_discovery: bool) -> Vec<std::net::SocketAddr> {
    let mut candidates = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for addr in addrs {
        if use_discovery {
            if let Some(ep) = discovered.get(addr) {
                if seen.insert(*ep) {
                    candidates.push(*ep);
                }
            }
        }
        let ep = std::net::SocketAddr::new(*addr, port);
        if seen.insert(ep) {
            candidates.push(ep);
        }
    }
    candidates
}

struct AnyCertVerifier;

impl std::fmt::Debug for AnyCertVerifier {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("AnyCertVerifier")
    }
}

impl rustls::client::danger::ServerCertVerifier for AnyCertVerifier {
    fn verify_server_cert(
        &self,
        _end_entity: &rustls::pki_types::CertificateDer<'_>,
        _intermediates: &[rustls::pki_types::CertificateDer<'_>],
        _server_name: &rustls::pki_types::ServerName<'_>,
        _ocsp_response: &[u8],
        _now: rustls::pki_types::UnixTime,
    ) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
        Ok(rustls::client::danger::ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &rustls::pki_types::CertificateDer<'_>,
        _dss: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Ok(rustls::client::danger::HandshakeSignatureValid::assertion())
    }

    fn verify_tls13_signature(
        &self,
        _message: &[u8],
        _cert: &rustls::pki_types::CertificateDer<'_>,
        _dss: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Ok(rustls::client::danger::HandshakeSignatureValid::assertion())
    }

    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        vec![
            rustls::SignatureScheme::RSA_PKCS1_SHA256,
            rustls::SignatureScheme::RSA_PKCS1_SHA384,
            rustls::SignatureScheme::RSA_PKCS1_SHA512,
            rustls::SignatureScheme::ECDSA_NISTP256_SHA256,
            rustls::SignatureScheme::ECDSA_NISTP384_SHA384,
            rustls::SignatureScheme::ECDSA_NISTP521_SHA512,
            rustls::SignatureScheme::RSA_PSS_SHA256,
            rustls::SignatureScheme::RSA_PSS_SHA384,
            rustls::SignatureScheme::RSA_PSS_SHA512,
            rustls::SignatureScheme::ED25519,
        ]
    }
}

pub fn resolve_tailnet_identity(client: &crate::syncconfig::RestClient, addrs: &[std::net::IpAddr], port: u16, discovery: bool) -> Result<crate::invite::Invite, String> {
    let discovered = if discovery {
        discovery_endpoints(client)
    } else {
        std::collections::HashMap::new()
    };
    let candidates = tailnet_candidates(addrs, &discovered, port, discovery);
    if candidates.is_empty() {
        return Err("no usable tailnet address".into());
    }
    let (tx, rx) = std::sync::mpsc::channel();
    let mut pending = 0;
    for endpoint in candidates {
        let sender = tx.clone();
        std::thread::spawn(move || {
            let _ = sender.send(probe_bep_endpoint(endpoint));
        });
        pending += 1;
    }
    drop(tx);
    let mut last_err: Option<String> = None;
    while pending > 0 {
        match rx.recv() {
            Ok(Ok(invite)) => return Ok(invite),
            Ok(Err(e)) => last_err = Some(e),
            Err(_) => break,
        }
        pending -= 1;
    }
    Err(last_err.unwrap_or_else(|| "no usable tailnet address".into()))
}

fn bep_client_config() -> std::sync::Arc<rustls::ClientConfig> {
    static CACHED: std::sync::OnceLock<std::sync::Arc<rustls::ClientConfig>> = std::sync::OnceLock::new();
    CACHED.get_or_init(|| {
        let provider = rustls::crypto::ring::default_provider();
        let mut config = rustls::ClientConfig::builder_with_provider(provider.into())
            .with_protocol_versions(&[&rustls::version::TLS13])
            .expect("TLS 1.3 is supported by the ring provider")
            .dangerous()
            .with_custom_certificate_verifier(std::sync::Arc::new(AnyCertVerifier))
            .with_no_client_auth();
        config.alpn_protocols = vec![b"bep/1.0".to_vec()];
        std::sync::Arc::new(config)
    }).clone()
}

fn probe_bep_endpoint(endpoint: std::net::SocketAddr) -> Result<crate::invite::Invite, String> {
    use sha2::Digest;
    if crate::invite::valid_node_addr(&endpoint.ip()).is_err() {
        return Err(format!("{} is not a tailnet address; refusing to identify arbitrary hosts", endpoint.ip()));
    }
    let stream = std::net::TcpStream::connect_timeout(
        &match endpoint {
            std::net::SocketAddr::V4(a) => std::net::SocketAddr::V4(a),
            std::net::SocketAddr::V6(a) => std::net::SocketAddr::V6(a),
        },
        std::time::Duration::from_secs(5),
    ).map_err(|e| format!("no Syncthing listener answered at {}: {}", endpoint, e))?;
    let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(8)));
    let _ = stream.set_write_timeout(Some(std::time::Duration::from_secs(8)));
    let server_name = rustls::pki_types::ServerName::try_from("syncthing")
        .map_err(|_| "invalid server name".to_string())?
        .to_owned();
    let conn = rustls::ClientConnection::new(bep_client_config(), server_name)
        .map_err(|e| format!("the listener at {} did not complete the Syncthing TLS handshake: {}", endpoint, e))?;
    let mut tls = rustls::StreamOwned::new(conn, stream);
    loop {
        if tls.conn.is_handshaking() {
            match tls.conn.complete_io(&mut tls.sock) {
                Ok(_) => continue,
                Err(e) => return Err(format!("the listener at {} did not complete the Syncthing TLS handshake: {}", endpoint, e)),
            }
        }
        break;
    }
    if tls.conn.alpn_protocol() != Some(b"bep/1.0") {
        return Err(format!(
            "the listener at {} is not a Syncthing BEP endpoint (ALPN {:?})",
            endpoint,
            tls.conn.alpn_protocol().map(|p| String::from_utf8_lossy(p).into_owned())
        ));
    }
    let certs = tls.conn.peer_certificates().unwrap_or(&[]);
    if certs.len() != 1 {
        return Err(format!("the listener at {} presented {} certificates instead of one", endpoint, certs.len()));
    }
    let sum: [u8; 32] = sha2::Sha256::digest(certs[0].as_ref()).into();
    let id = crate::invite::device_id_from_sha256(&sum);
    Ok(crate::invite::Invite {
        id,
        endpoint_v4: Some(endpoint.ip()),
        endpoint_port: endpoint.port(),
        endpoint_is_v6: endpoint.ip().is_ipv6(),
    })
}

pub fn resolve_tailnet_peer(client: &crate::syncconfig::RestClient, endpoint: std::net::SocketAddr) -> Result<crate::invite::Invite, String> {
    let _ = client;
    probe_bep_endpoint(endpoint)
}

#[derive(Clone, Debug)]
pub struct FolderEntry {
    pub id: String,
    pub label: String,
    pub path: String,
    pub resolved_path: String,
    pub folder_type: String,
    pub devices: Vec<String>,
}

pub fn list_folders(client: &crate::syncconfig::RestClient) -> Result<Vec<FolderEntry>, String> {
    let data = client.do_request("GET", "/rest/roosync/v1/folders", None)?;
    let value: serde_json::Value = serde_json::from_slice(&data)
        .map_err(|_| "the Syncthing GUI returned an unexpected folder list".to_string())?;
    let mut out = Vec::new();
    for f in value.as_array().cloned().unwrap_or_default() {
        out.push(FolderEntry {
            id: f.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            label: f.get("label").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            path: f.get("path").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            resolved_path: f.get("resolvedPath").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            folder_type: f.get("type").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            devices: f.get("devices").and_then(|v| v.as_array()).map(|a| {
                a.iter().filter_map(|d| d.get("deviceID").and_then(|x| x.as_str()).map(String::from)).collect()
            }).unwrap_or_default(),
        });
    }
    Ok(out)
}

pub fn canonical_of(raw: &str) -> String {
    crate::invite::canonical_device_id(raw).unwrap_or_default()
}

pub fn same_resolved_path(a: &str, b: &str) -> bool {
    if a.is_empty() || b.is_empty() {
        return false;
    }
    if a == b {
        return true;
    }
    let (ca, cb) = (std::fs::canonicalize(a), std::fs::canonicalize(b));
    match (ca, cb) {
        (Ok(pa), Ok(pb)) => pa == pb,
        _ => false,
    }
}

#[derive(Clone, Debug)]
pub struct FolderRow {
    pub folder: FolderEntry,
    pub row: String,
    pub key: String,
    pub shared: bool,
    pub new_path: bool,
}

pub fn folder_rows(folders: &[FolderEntry], canonical: &str) -> Vec<FolderRow> {
    let mut rows = Vec::new();
    for folder in folders {
        let label = if folder.label.is_empty() { &folder.id } else { &folder.label };
        let shared = folder.devices.iter().any(|d| canonical_of(d) == canonical);
        rows.push(FolderRow {
            folder: folder.clone(),
            row: format!("{} — {} [{}]", label, folder.path, folder.id),
            key: format!("cfg:{}", folder.id),
            shared,
            new_path: false,
        });
    }
    rows
}

pub fn default_folder_type(client: &crate::syncconfig::RestClient) -> Result<String, String> {
    let data = client.do_request("GET", "/rest/config/defaults/folder", None)?;
    let value: serde_json::Value = serde_json::from_slice(&data)
        .map_err(|_| "the Syncthing GUI returned unexpected folder defaults".to_string())?;
    Ok(value.get("type").and_then(|v| v.as_str()).unwrap_or("").to_string())
}

pub fn folders_needing_passwords(client: &crate::syncconfig::RestClient, chosen: &[FolderRow]) -> Result<Vec<String>, String> {
    let mut defaults_type: Option<String> = None;
    let mut needing = Vec::new();
    for r in chosen {
        let mut folder_type = r.folder.folder_type.clone();
        if r.new_path {
            if defaults_type.is_none() {
                defaults_type = Some(default_folder_type(client)?);
            }
            folder_type = defaults_type.clone().unwrap_or_default();
        }
        if folder_type == "receiveencrypted" {
            continue;
        }
        needing.push(r.key.clone());
    }
    Ok(needing)
}

pub fn share_staged_folder(client: &crate::syncconfig::RestClient, canonical: &str, untrusted: bool, r: &FolderRow, password: &str) -> Result<(), String> {
    let mut request = serde_json::json!({
        "deviceID": canonical,
        "expectedUntrusted": untrusted,
    });
    if !password.is_empty() {
        request["encryptionPassword"] = serde_json::Value::String(password.to_string());
    }
    if r.new_path {
        request["pickedPath"] = serde_json::Value::String(r.folder.path.clone());
    } else {
        request["folderID"] = serde_json::Value::String(r.folder.id.clone());
        request["expectedPath"] = serde_json::Value::String(r.folder.path.clone());
    }
    let data = match client.do_request("POST", "/rest/roosync/v1/share", Some(request.to_string().as_bytes())) {
        Ok(d) => d,
        Err(e) => {
            if !password.is_empty() {
                return Err(format!("the daemon refused the encrypted share ({})", e));
            }
            return Err(e);
        }
    };
    let saved: serde_json::Value = serde_json::from_slice(&data)
        .map_err(|_| "the daemon returned an unexpected share response".to_string())?;
    let saved_id = saved.get("id").and_then(|v| v.as_str()).unwrap_or("");
    let saved_path = saved.get("path").and_then(|v| v.as_str()).unwrap_or("");
    if saved_id.is_empty() {
        return Err("the daemon returned an unexpected share response".into());
    }
    if !r.new_path {
        if saved_id != r.folder.id {
            return Err(format!("the daemon shared folder {} instead of the selected {}", saved_id, r.folder.id));
        }
        if saved_path != r.folder.path {
            return Err(format!("the daemon reports the shared folder path as {:?} instead of the selected {:?}", saved_path, r.folder.path));
        }
    }
    Ok(())
}

fn share_batch(client: &crate::syncconfig::RestClient, canonical: &str, untrusted: bool, chosen: &[FolderRow], passwords: &std::collections::HashMap<String, String>) -> Result<Vec<Result<(), String>>, String> {
    let mut items = Vec::new();
    for r in chosen {
        let password = passwords.get(&r.key).cloned().unwrap_or_default();
        let mut item = serde_json::json!({});
        if !password.is_empty() {
            item["encryptionPassword"] = serde_json::Value::String(password);
        }
        if r.new_path {
            item["pickedPath"] = serde_json::Value::String(r.folder.path.clone());
        } else {
            item["folderID"] = serde_json::Value::String(r.folder.id.clone());
            item["expectedPath"] = serde_json::Value::String(r.folder.path.clone());
        }
        items.push(item);
    }
    let request = serde_json::json!({
        "deviceID": canonical,
        "expectedUntrusted": untrusted,
        "items": items,
    });
    let data = client.do_request("POST", "/rest/roosync/v1/share-batch", Some(request.to_string().as_bytes()))?;
    let rows: Vec<serde_json::Value> = serde_json::from_slice(&data)
        .map_err(|_| "the daemon returned an unexpected batch share response".to_string())?;
    let mut results = Vec::new();
    for (i, r) in chosen.iter().enumerate() {
        let row = rows.get(i).cloned().unwrap_or(serde_json::Value::Null);
        let ok = row.get("ok").and_then(|v| v.as_bool()).unwrap_or(false);
        if ok {
            let saved_id = row.get("id").and_then(|v| v.as_str()).unwrap_or("");
            let saved_path = row.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if saved_id.is_empty() {
                results.push(Err("the daemon returned an unexpected share response".into()));
                continue;
            }
            if !r.new_path && saved_id != r.folder.id {
                results.push(Err(format!("the daemon shared folder {} instead of the selected {}", saved_id, r.folder.id)));
                continue;
            }
            if !r.new_path && saved_path != r.folder.path {
                results.push(Err(format!("the daemon reports the shared folder path as {:?} instead of the selected {:?}", saved_path, r.folder.path)));
                continue;
            }
            results.push(Ok(()));
        } else {
            let message = row.get("error").and_then(|v| v.as_str()).unwrap_or("the daemon refused the share").to_string();
            let password = passwords.get(&r.key).cloned().unwrap_or_default();
            if !password.is_empty() {
                results.push(Err(format!("the daemon refused the encrypted share ({})", message)));
            } else {
                results.push(Err(message));
            }
        }
    }
    Ok(results)
}

pub fn share_chosen_folders(client: &crate::syncconfig::RestClient, canonical: &str, display_name: &str, chosen: &[FolderRow], passwords: &std::collections::HashMap<String, String>) -> Result<Vec<String>, String> {
    let device = get_device_config(client, canonical)
        .map_err(|_| format!("the device {} is not configured in Syncthing anymore", display_name))?;
    let batch = share_batch(client, canonical, device.untrusted, chosen, passwords);
    let use_fallback = match &batch {
        Err(e) => crate::syncconfig::rest_status_of(e) == Some(404),
        Ok(_) => false,
    };
    let mut shared = Vec::new();
    let mut failures = Vec::new();
    if use_fallback {
        for r in chosen {
            let password = passwords.get(&r.key).cloned().unwrap_or_default();
            match share_staged_folder(client, canonical, device.untrusted, r, &password) {
                Ok(()) => shared.push(r.row.clone()),
                Err(e) => failures.push(format!("{}: {}", r.row, e)),
            }
        }
    } else {
        let results = batch?;
        for (r, result) in chosen.iter().zip(results.into_iter()) {
            match result {
                Ok(()) => shared.push(r.row.clone()),
                Err(e) => failures.push(format!("{}: {}", r.row, e)),
            }
        }
    }
    if !failures.is_empty() && !shared.is_empty() {
        return Err(format!(
            "shared {} folder(s), but {} failed:\n{}\nReopen the folder list to retry the failed ones.",
            shared.len(), failures.len(), failures.join("\n")
        ));
    }
    if !failures.is_empty() {
        return Err(format!("no folder was shared:\n{}", failures.join("\n")));
    }
    Ok(shared)
}

#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct SnapshotDevice {
    #[serde(rename = "deviceID", default)]
    pub device_id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub untrusted: bool,
    #[serde(default)]
    pub paused: bool,
    #[serde(default)]
    pub addresses: Vec<String>,
    #[serde(rename = "allowedNetworks", default)]
    pub allowed_networks: Vec<String>,
}

#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct SnapshotFolderDevice {
    #[serde(rename = "deviceID", default)]
    pub device_id: String,
}

#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct SnapshotFolderStatus {
    #[serde(default)]
    pub state: String,
    #[serde(rename = "stateChanged", default)]
    pub state_changed: String,
    #[serde(rename = "needFiles", default)]
    pub need_files: i64,
    #[serde(rename = "needBytes", default)]
    pub need_bytes: i64,
    #[serde(rename = "pullErrors", default)]
    pub pull_errors: i64,
    #[serde(rename = "globalBytes", default)]
    pub global_bytes: i64,
    #[serde(rename = "inSyncBytes", default)]
    pub in_sync_bytes: i64,
    #[serde(default)]
    pub sequence: i64,
}

#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct SnapshotFolder {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub path: String,
    #[serde(rename = "resolvedPath", default)]
    pub resolved_path: String,
    #[serde(rename = "type", default)]
    pub folder_type: String,
    #[serde(default)]
    pub paused: bool,
    #[serde(default)]
    pub devices: Vec<SnapshotFolderDevice>,
    #[serde(default)]
    pub status: Option<SnapshotFolderStatus>,
    #[serde(default)]
    pub transfer: Option<crate::transfers::Transfers>,
}

#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct SnapshotOptions {
    #[serde(rename = "localAnnounceEnabled", default)]
    pub local_announce_enabled: bool,
    #[serde(rename = "globalAnnounceEnabled", default)]
    pub global_announce_enabled: bool,
    #[serde(rename = "relaysEnabled", default)]
    pub relays_enabled: bool,
    #[serde(rename = "natEnabled", default)]
    pub nat_enabled: bool,
    #[serde(rename = "maxSendKbps", default)]
    pub max_send_kbps: i64,
    #[serde(rename = "maxRecvKbps", default)]
    pub max_recv_kbps: i64,
}

#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct SnapshotConnection {
    #[serde(default)]
    pub connected: bool,
    #[serde(default)]
    pub paused: bool,
    #[serde(rename = "type", default)]
    pub conn_type: String,
    #[serde(rename = "inBytesTotal", default)]
    pub in_bytes_total: i64,
    #[serde(rename = "outBytesTotal", default)]
    pub out_bytes_total: i64,
}

#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct SnapshotPendingDevice {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub address: String,
}

#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct SnapshotPendingFolderOffer {
    #[serde(default)]
    pub label: String,
    #[serde(rename = "receiveEncrypted", default)]
    pub receive_encrypted: bool,
    #[serde(rename = "remoteEncrypted", default)]
    pub remote_encrypted: bool,
}

#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct SnapshotPendingFolder {
    #[serde(rename = "offeredBy", default)]
    pub offered_by: std::collections::HashMap<String, SnapshotPendingFolderOffer>,
}

#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct Snapshot {
    #[serde(rename = "myID", default)]
    pub my_id: String,
    #[serde(rename = "startTime", default)]
    pub start_time: String,
    #[serde(default)]
    pub devices: Vec<SnapshotDevice>,
    #[serde(default)]
    pub folders: Vec<SnapshotFolder>,
    #[serde(default)]
    pub connections: serde_json::Value,
    #[serde(rename = "deviceStats", default)]
    pub device_stats: serde_json::Value,
    #[serde(rename = "pendingDevices", default)]
    pub pending_devices: Option<std::collections::HashMap<String, SnapshotPendingDevice>>,
    #[serde(rename = "pendingFolders", default)]
    pub pending_folders: Option<std::collections::HashMap<String, SnapshotPendingFolder>>,
    #[serde(default)]
    pub options: SnapshotOptions,
}

impl Snapshot {
    pub fn check_offer_ids(&self) -> Result<(), &'static str> {
        let Some(pending) = &self.pending_folders else { return Ok(()) };
        if pending.is_empty() { return Ok(()); }
        let mut ids = std::collections::HashMap::new();
        for id in self.folders.iter().map(|folder| &folder.id).chain(pending.keys()) {
            if let Some(previous) = ids.insert(id.nfc().collect::<String>(), id) {
                if previous != id {
                    return Err("Folder IDs differ only by Unicode normalization. Review them on the sending device.");
                }
            }
        }
        Ok(())
    }

    pub fn require_offer(&self, id: &str, device: &str) -> Result<&SnapshotPendingFolderOffer, String> {
        self.check_offer_ids()?;
        let pending = self
            .pending_folders
            .as_ref()
            .ok_or_else(|| "Pending folder offers were temporarily unavailable. Refresh and try again.".to_string())?;
        pending.get(id).and_then(|folder| folder.offered_by.get(device))
            .ok_or_else(|| "This folder offer changed. Review the pending shares again.".to_string())
    }
}

#[derive(Debug)]
pub enum SnapshotError {
    NotFound,
    Transport(String),
}

impl std::fmt::Display for SnapshotError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            SnapshotError::NotFound => write!(f, "the RooSync snapshot endpoint is missing"),
            SnapshotError::Transport(e) => write!(f, "{}", e),
        }
    }
}

pub fn fetch_snapshot(client: &crate::syncconfig::RestClient) -> Result<Snapshot, SnapshotError> {
    match client.do_full("GET", "/rest/roosync/v1/snapshot?includeTransfers=1", None) {
        crate::syncconfig::RestOutcome::Ok(data) => serde_json::from_slice(&data)
            .map_err(|e| SnapshotError::Transport(format!("the Syncthing GUI returned an unexpected snapshot: {}", e))),
        crate::syncconfig::RestOutcome::Status(err) if err.status_code == 404 => Err(SnapshotError::NotFound),
        crate::syncconfig::RestOutcome::Status(err) => Err(SnapshotError::Transport(err.to_string())),
        crate::syncconfig::RestOutcome::Failed(err) => Err(SnapshotError::Transport(err)),
    }
}
