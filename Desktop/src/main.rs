mod invite;
mod pair;
mod runtime;
mod syncconfig;
mod tailscale;

fn main() -> std::process::ExitCode {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    if args.len() != 1 || args[0] != "invite" {
        eprintln!("Usage: roosync invite");
        return std::process::ExitCode::from(2);
    }
    match pair::generate_invite() {
        Ok(invite) => {
            println!("{}", invite.url());
            std::process::ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("roosync: {e}");
            std::process::ExitCode::FAILURE
        }
    }
}
