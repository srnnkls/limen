//! `limen-io`: `hook <provider>` runs one hook through the holder, `serve` runs the holder and `terminal` prints the hc socket and terminal showing the agent.
#![forbid(unsafe_code)]

use std::process::ExitCode;

use limen_io::holder::{self, HolderError, NOT_OWNER};
use limen_io::hook;
use limen_io::hook::model::Provider;
use limen_io::origin::Origin;
use limen_io::runtime::Runtime;

const USAGE: &str =
    "usage: limen-io hook <claude|codex|pi|omp> | limen-io serve | limen-io terminal";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let var = |name: &str| std::env::var(name).ok();
    match args
        .iter()
        .map(String::as_str)
        .collect::<Vec<_>>()
        .as_slice()
    {
        ["hook", provider] => {
            if let Some(provider) = Provider::parse(provider) {
                let cwd = std::env::current_dir().unwrap_or_default();
                hook::run(provider, std::io::stdin(), std::io::stdout(), &cwd, var);
            }
            ExitCode::SUCCESS
        }
        ["terminal"] => match Origin::read(var).and_then(|origin| origin.terminal) {
            Some(terminal) => {
                println!("{}\n{}", terminal.socket, terminal.id);
                ExitCode::SUCCESS
            }
            None => ExitCode::FAILURE,
        },
        ["serve"] => match holder::serve(&Runtime::from_env(var)) {
            Ok(()) => ExitCode::SUCCESS,
            Err(HolderError::NotOwner) => ExitCode::from(u8::try_from(NOT_OWNER).unwrap_or(1)),
            Err(error) => {
                eprintln!("limen-io: {error}");
                ExitCode::FAILURE
            }
        },
        ["--version"] => {
            println!("limen-io {}", env!("CARGO_PKG_VERSION"));
            ExitCode::SUCCESS
        }
        _ => {
            eprintln!("{USAGE}");
            ExitCode::from(2)
        }
    }
}
