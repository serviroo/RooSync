pub mod agent;
pub mod engine;
pub mod firewall;
mod http_keepalive;
pub mod invite;
pub mod pair;
pub mod policy;
pub mod power;
pub mod register;
pub mod settings;
pub mod status;
pub mod syncconfig;
pub mod tailscale;
pub mod transfers;

pub fn mutate_and_apply(mutate: impl FnOnce(&mut settings::PersistedSettings)) -> Result<settings::PersistedSettings, String> {
    let updated = settings::mutate_settings(mutate)?;
    if let Ok(client) = syncconfig::open_local_syncthing() {
        let _ = policy::apply_power_policy(&client);
    }
    Ok(updated)
}
