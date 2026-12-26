use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

const MANAGED_HEADER: &str = "# managed-by: makeshack\n";

struct TempDir(PathBuf);

impl TempDir {
    fn new(label: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path =
            std::env::temp_dir().join(format!("makeshack-{label}-{}-{nanos}", std::process::id()));
        fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn collect_files(dir: &Path) -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = fs::read_dir(dir)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| path.is_file())
        .collect();
    files.sort();
    files
}

#[test]
fn subcommands_support_help_flags_and_check_rejects_bogus_args() {
    let bin = env!("CARGO_BIN_EXE_makeshack");

    for flag in ["--help", "-h"] {
        let top = Command::new(bin).arg(flag).output().unwrap();
        assert_eq!(top.status.code(), Some(0), "top-level {flag} should exit 0");
        let top_out = String::from_utf8_lossy(&top.stdout);
        assert!(top_out.contains("usage: makeshack <command> [options]"));
    }

    for (cmd, expected) in [
        ("check", "usage: makeshack check"),
        ("init", "usage: makeshack init"),
        ("status", "usage: makeshack status"),
        ("apply", "usage: makeshack apply"),
        ("eject", "usage: makeshack eject"),
        ("backup", "usage: makeshack backup"),
    ] {
        for flag in ["--help", "-h"] {
            let out = Command::new(bin).args([cmd, flag]).output().unwrap();
            assert_eq!(out.status.code(), Some(0), "{cmd} {flag} should exit 0");
            let stdout = String::from_utf8_lossy(&out.stdout);
            assert!(
                stdout.contains(expected),
                "{cmd} {flag} stdout missing '{expected}': {stdout}"
            );
        }
    }

    let bogus = Command::new(bin)
        .args(["check", "--bogus"])
        .output()
        .unwrap();
    assert_eq!(bogus.status.code(), Some(2));
    let bogus_err = String::from_utf8_lossy(&bogus.stderr);
    assert!(bogus_err.contains("unknown check flag: --bogus"));

    let pos = Command::new(bin).args(["check", "extra"]).output().unwrap();
    assert_eq!(pos.status.code(), Some(2));
    let pos_err = String::from_utf8_lossy(&pos.stderr);
    assert!(pos_err.contains("unexpected positional argument 'extra'"));
}

#[test]
fn init_apply_eject_lifecycle_roundtrip() {
    let bin = env!("CARGO_BIN_EXE_makeshack");
    let tmp = TempDir::new("cli-lifecycle");
    let project_dir = tmp.path().join("project");
    let site_dir = tmp.path().join("site");
    let systemd_dir = tmp.path().join("systemd");
    let stack_dir = tmp.path().join("stack");
    let config_path = project_dir.join("makeshack.toml");
    let caddyfile_path = stack_dir.join("Caddyfile");

    let init = Command::new(bin)
        .env_remove("HOME")
        .args([
            "init",
            "--template",
            "static-site",
            "--dir",
            project_dir.to_str().unwrap(),
            "--site-dir",
            site_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert_eq!(
        init.status.code(),
        Some(0),
        "init failed: stdout={} stderr={}",
        String::from_utf8_lossy(&init.stdout),
        String::from_utf8_lossy(&init.stderr)
    );
    assert!(config_path.is_file(), "expected makeshack.toml to exist");
    assert!(
        site_dir.join("index.html").is_file(),
        "expected index.html to exist"
    );

    let apply = Command::new(bin)
        .env_remove("HOME")
        .args([
            "apply",
            "--config",
            config_path.to_str().unwrap(),
            "--systemd-dir",
            systemd_dir.to_str().unwrap(),
            "--stack-dir",
            stack_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert_eq!(
        apply.status.code(),
        Some(0),
        "apply failed: stdout={} stderr={}",
        String::from_utf8_lossy(&apply.stdout),
        String::from_utf8_lossy(&apply.stderr)
    );

    let quadlet_files = collect_files(&systemd_dir);
    assert!(
        !quadlet_files.is_empty(),
        "expected at least one rendered Quadlet unit in {}",
        systemd_dir.display()
    );
    assert!(caddyfile_path.is_file(), "expected Caddyfile to exist");

    let mut rendered = Vec::new();
    for path in quadlet_files.into_iter().chain(collect_files(&stack_dir)) {
        let content = fs::read_to_string(&path).unwrap();
        assert!(
            content.starts_with(MANAGED_HEADER),
            "expected managed header in {}",
            path.display()
        );
        rendered.push((path, content));
    }

    let eject = Command::new(bin)
        .env_remove("HOME")
        .args([
            "eject",
            "--systemd-dir",
            systemd_dir.to_str().unwrap(),
            "--stack-dir",
            stack_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert_eq!(
        eject.status.code(),
        Some(0),
        "eject failed: stdout={} stderr={}",
        String::from_utf8_lossy(&eject.stdout),
        String::from_utf8_lossy(&eject.stderr)
    );

    for (path, before) in rendered {
        assert!(
            path.is_file(),
            "expected file to remain after eject: {}",
            path.display()
        );
        let after = fs::read_to_string(&path).unwrap();
        assert!(
            !after.starts_with(MANAGED_HEADER),
            "expected managed header to be stripped from {}",
            path.display()
        );
        assert_eq!(
            after,
            before.strip_prefix(MANAGED_HEADER).unwrap(),
            "expected file body to remain intact in {}",
            path.display()
        );
    }
}
