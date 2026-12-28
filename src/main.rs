fn main() {
    let code = unsafe { blue_fairy::bluefairy_run_app() };
    std::process::exit(code);
}
