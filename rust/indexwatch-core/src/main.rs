use indexwatch_core::run_cli_with;
use std::io::Write;

fn main() {
    let argv: Vec<String> = std::env::args().skip(1).collect();
    let outcome = run_cli_with(
        &argv,
        &indexwatch_core::unix_now,
        &|secs| std::thread::sleep(std::time::Duration::from_secs(secs)),
        &|chunk| {
            print!("{}", chunk);
            let _ = std::io::stdout().flush();
        },
    );
    if !outcome.stderr.is_empty() {
        eprint!("{}", outcome.stderr);
        let _ = std::io::stderr().flush();
    }
    std::process::exit(outcome.code);
}
