#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]
use roosync::agent;
use roosync::pair;
use roosync::register;

fn usage() {
    eprintln!("roosync - RooSync Tailscale pairing companion\n\nUsage:\n  roosync                 open the RooSync window\n  roosync invite          print this device's pairing invite link\n  roosync open <url>      review a pairing invite, then connect on approval\n  roosync register        register the roosync:// link handler for this user\n  roosync agent           keep the RooSync engine running in the background");
}

fn fatal(err: String) -> ! {
    eprintln!("roosync: {}", err);
    std::process::exit(1)
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        if let Err(e) = ui_entry() {
            fatal(e);
        }
        return;
    }
    match args[0].as_str() {
        "invite" => {
            if args.len() != 1 {
                usage();
                std::process::exit(2);
            }
            match pair::generate_invite() {
                Ok(invite) => println!("{}", invite.url()),
                Err(e) => fatal(e),
            }
        }
        "open" => {
            if args.len() != 2 {
                usage();
                std::process::exit(2);
            }
            if let Err(e) = ui_open_invite(&args[1]) {
                fatal(e);
            }
        }
        "agent" => {
            if let Err(e) = agent::agent_loop() {
                fatal(e);
            }
        }
        "register" => {
            if let Err(e) = register::register_url_handler() {
                fatal(e);
            }
            println!("roosync:// links now open with roosync for this user.");
        }
        "help" | "-h" | "--help" => usage(),
        _ => {
            usage();
            std::process::exit(2);
        }
    }
}

#[cfg(feature = "ui")]
fn ui_entry() -> Result<(), String> {
    ui::run_main_window(None)
}

#[cfg(not(feature = "ui"))]
fn ui_entry() -> Result<(), String> {
    eprintln!("roosync: this build has no window support; use the agent, invite, open and register commands");
    std::process::exit(1)
}

#[cfg(feature = "ui")]
fn ui_open_invite(url: &str) -> Result<(), String> {
    ui::run_main_window(Some(url.to_string()))
}

#[cfg(not(feature = "ui"))]
fn ui_open_invite(_url: &str) -> Result<(), String> {
    Err("this build has no window support".into())
}

#[cfg(feature = "ui")]
mod ui;
