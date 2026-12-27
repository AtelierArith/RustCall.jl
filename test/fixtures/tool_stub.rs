// A native executable lets tests replace an interpreter in place even on
// platforms where a shebang is not executable. Forward stdin as well as argv
// because PyO3 can pass a Python script on the child's standard input.
fn main() {
    if let Some(python) = option_env!("RUSTCALL_FIXTURE_PYTHON") {
        let status = std::process::Command::new(python)
            .args(std::env::args_os().skip(1))
            .status()
            .expect("could not run the fixture interpreter");
        std::process::exit(status.code().unwrap_or(1));
    }
    println!("{}", env!("RUSTCALL_FIXTURE_REPLY"));
}
