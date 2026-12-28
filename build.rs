use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=native/macos_bridge.m");

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR not set"));
    let obj_path = out_dir.join("macos_bridge.o");
    let lib_path = out_dir.join("libmacos_bridge.a");

    let status = Command::new("clang")
        .args([
            "-fobjc-arc",
            "-Oz",
            "-Wall",
            "-Wextra",
            "-Wno-unused-parameter",
            "-c",
            "native/macos_bridge.m",
            "-o",
        ])
        .arg(&obj_path)
        .status()
        .expect("failed to invoke clang");
    assert!(status.success(), "clang failed to compile native/macos_bridge.m");

    let ar_status = Command::new("ar")
        .args(["crus"])
        .arg(&lib_path)
        .arg(&obj_path)
        .status()
        .expect("failed to invoke ar");
    assert!(ar_status.success(), "ar failed to archive libmacos_bridge.a");

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=macos_bridge");

    for fw in [
        "Cocoa",
        "CoreFoundation",
        "IOKit",
        "IOBluetooth",
        "CoreAudio",
        "QuartzCore",
    ] {
        println!("cargo:rustc-link-lib=framework={fw}");
    }
}
