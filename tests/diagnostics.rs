#![cfg(all(feature = "renderer", any(target_os = "macos", windows)))]
use std::process::Command;

#[test]
fn explicit_local_reports_distinguish_open_from_format_without_paths() {
    let root = std::env::current_dir().unwrap();
    for (name, stage) in [
        ("private-missing.wav", "input.open"),
        ("Cargo.toml", "wave.validate"),
    ] {
        let run = Command::new(env!("CARGO_BIN_EXE_mpx"))
            .args(["play", "--local"])
            .arg(root.join(name))
            .arg("--diagnostics")
            .output()
            .unwrap();
        assert_eq!(run.status.code(), Some(4));
        assert!(run.stderr.is_empty());
        let text = String::from_utf8(run.stdout).unwrap();
        assert!(!text.contains(name) && !text.contains(&*root.to_string_lossy()));
        assert!(text.contains(stage) && !text.contains("output.drain"));
        assert!(text.lines().next().unwrap().contains("capture.begin"));
        assert!(text.lines().last().unwrap().contains("capture.end"));
        assert!(text.lines().all(|s| s.len() < 512));
    }
}
