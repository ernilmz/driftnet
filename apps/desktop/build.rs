fn main() {
    println!("cargo:rerun-if-changed=src/discord_voice.m");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        cc::Build::new()
            .file("src/discord_voice.m")
            .flag("-fobjc-arc")
            .compile("drift_discord_voice");
        for framework in ["AppKit", "ApplicationServices", "Security"] {
            println!("cargo:rustc-link-lib=framework={framework}");
        }
    }
    tauri_build::build();
}
