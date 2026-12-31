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

#[test]
fn backup_app_db_apply_and_eject_roundtrip() {
    let bin = env!("CARGO_BIN_EXE_makeshack");
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let config_path = root.join("tests/fixtures/backup_app_db/makeshack.toml");
    let tmp = TempDir::new("cli-backup-roundtrip");
    let systemd_dir = tmp.path().join("systemd");
    let stack_dir = tmp.path().join("stack");
    let user_systemd_dir = tmp.path().join("systemd-user");
    fs::create_dir_all(&stack_dir).unwrap();

    // Plant an unmanaged .env file that apply and eject must never touch
    let env_file = stack_dir.join("db.env");
    fs::write(&env_file, "POSTGRES_PASSWORD=keepme\n").unwrap();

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
            "--user-systemd-dir",
            user_systemd_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    let apply_stdout = String::from_utf8_lossy(&apply.stdout);
    assert_eq!(
        apply.status.code(),
        Some(0),
        "apply failed: stdout={} stderr={}",
        apply_stdout,
        String::from_utf8_lossy(&apply.stderr)
    );
    assert!(
        apply_stdout.contains("AUTO-EXCLUDED"),
        "expected AUTO-EXCLUDED notice in stdout: {apply_stdout}"
    );

    let spec_path = stack_dir.join("backup.spec");
    let svc_path = user_systemd_dir.join("stack-backup.service");
    let timer_path = user_systemd_dir.join("stack-backup.timer");

    for path in [&spec_path, &svc_path, &timer_path] {
        let content = fs::read_to_string(path).unwrap();
        assert!(
            content.starts_with(MANAGED_HEADER),
            "expected managed header in {}",
            path.display()
        );
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(&spec_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "backup.spec must have mode 0600");
    }

    let eject = Command::new(bin)
        .env_remove("HOME")
        .args([
            "eject",
            "--systemd-dir",
            systemd_dir.to_str().unwrap(),
            "--stack-dir",
            stack_dir.to_str().unwrap(),
            "--user-systemd-dir",
            user_systemd_dir.to_str().unwrap(),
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

    for path in [&spec_path, &svc_path, &timer_path] {
        let content = fs::read_to_string(path).unwrap();
        assert!(
            !content.starts_with(MANAGED_HEADER),
            "expected managed header stripped from {}",
            path.display()
        );
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(&spec_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "backup.spec must keep mode 0600 after eject");
    }
    assert_eq!(
        fs::read_to_string(&env_file).unwrap(),
        "POSTGRES_PASSWORD=keepme\n"
    );
}

#[test]
fn apply_requires_user_systemd_dir_for_staged_backup_but_not_v011() {
    let bin = env!("CARGO_BIN_EXE_makeshack");
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let tmp = TempDir::new("cli-staged-backup-guard");
    let fake_home = tmp.path().join("home");
    let systemd_dir = tmp.path().join("systemd");
    let stack_dir = tmp.path().join("stack");
    fs::create_dir_all(&fake_home).unwrap();

    // [backup] enabled with --systemd-dir + --stack-dir but no --user-systemd-dir => exit 2
    let backup_cfg = root.join("tests/fixtures/backup_app_db/makeshack.toml");
    let fail = Command::new(bin)
        .env("HOME", &fake_home)
        .args([
            "apply",
            "--config",
            backup_cfg.to_str().unwrap(),
            "--systemd-dir",
            systemd_dir.to_str().unwrap(),
            "--stack-dir",
            stack_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert_eq!(
        fail.status.code(),
        Some(2),
        "expected exit 2: stdout={} stderr={}",
        String::from_utf8_lossy(&fail.stdout),
        String::from_utf8_lossy(&fail.stderr)
    );
    let stderr = String::from_utf8_lossy(&fail.stderr);
    assert!(
        stderr.contains("--user-systemd-dir"),
        "expected --user-systemd-dir hint: {stderr}"
    );
    assert!(
        !fake_home.join(".config/systemd/user").exists(),
        "staged run must never touch $HOME/.config/systemd/user"
    );

    // 0.1.1 manifest without [backup] keeps working without --user-systemd-dir
    let v011_cfg = root.join("makeshack.toml");
    let ok = Command::new(bin)
        .env("HOME", &fake_home)
        .args([
            "apply",
            "--config",
            v011_cfg.to_str().unwrap(),
            "--systemd-dir",
            systemd_dir.to_str().unwrap(),
            "--stack-dir",
            stack_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert_eq!(
        ok.status.code(),
        Some(0),
        "v0.1.1 apply failed: stdout={} stderr={}",
        String::from_utf8_lossy(&ok.stdout),
        String::from_utf8_lossy(&ok.stderr)
    );
    assert!(
        !fake_home.join(".config/systemd/user").exists(),
        "v0.1.1 staged run must not create $HOME/.config/systemd/user"
    );
}

#[test]
fn apply_rejects_user_systemd_dir_alone_and_skips_home_runner_probe_when_staged() {
    let bin = env!("CARGO_BIN_EXE_makeshack");
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let tmp = TempDir::new("cli-user-usd-and-probe");
    let fake_home = tmp.path().join("home");
    let systemd_dir = tmp.path().join("systemd");
    let stack_dir = tmp.path().join("stack");
    let user_systemd_dir = tmp.path().join("systemd-user");
    fs::create_dir_all(&fake_home).unwrap();

    // --user-systemd-dir alone => exit 2 and zero writes under $HOME
    let backup_cfg = root.join("tests/fixtures/backup_app_db/makeshack.toml");
    let alone = Command::new(bin)
        .env("HOME", &fake_home)
        .args([
            "apply",
            "--config",
            backup_cfg.to_str().unwrap(),
            "--user-systemd-dir",
            user_systemd_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert_eq!(alone.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&alone.stderr).contains("--user-systemd-dir"),
        "expected --user-systemd-dir error: {}",
        String::from_utf8_lossy(&alone.stderr)
    );
    assert!(!fake_home.join(".config").exists());
    assert!(!user_systemd_dir.exists());

    // Plant an older stack-backup.sh exiting 1 under $HOME/.local/bin; staged apply must skip probing it
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let bin_dir = fake_home.join(".local/bin");
        fs::create_dir_all(&bin_dir).unwrap();
        let runner = bin_dir.join("stack-backup.sh");
        fs::write(&runner, "#!/bin/sh\nexit 1\n").unwrap();
        fs::set_permissions(&runner, fs::Permissions::from_mode(0o755)).unwrap();

        let staged = Command::new(bin)
            .env("HOME", &fake_home)
            .args([
                "apply",
                "--dry-run",
                "--config",
                backup_cfg.to_str().unwrap(),
                "--systemd-dir",
                systemd_dir.to_str().unwrap(),
                "--stack-dir",
                stack_dir.to_str().unwrap(),
                "--user-systemd-dir",
                user_systemd_dir.to_str().unwrap(),
            ])
            .output()
            .unwrap();
        assert_eq!(staged.status.code(), Some(0));
        let stdout = String::from_utf8_lossy(&staged.stdout);
        assert!(
            !stdout.contains("stack-backup.sh"),
            "staged apply must not probe $HOME/.local/bin/stack-backup.sh: {stdout}"
        );
    }
}

#[cfg(unix)]
#[test]
fn apply_reloads_again_after_a_failed_reload() {
    use std::os::unix::fs::PermissionsExt;

    let temp = TempDir::new("reload-again");
    let bin_dir = temp.path().join("bin");
    let log = temp.path().join("reloads");
    let config = temp.path().join("makeshack.toml");
    fs::create_dir_all(&bin_dir).unwrap();
    fs::write(&config, "[services.app]\nimage = \"alpine\"\n").unwrap();

    let apply = |systemctl_exit: u8, extra: &[&str]| {
        let systemctl = bin_dir.join("systemctl");
        fs::write(
            &systemctl,
            format!(
                "#!/bin/sh\necho \"$*\" >> '{}'\nexit {systemctl_exit}\n",
                log.display()
            ),
        )
        .unwrap();
        fs::set_permissions(&systemctl, fs::Permissions::from_mode(0o755)).unwrap();
        let out = Command::new(env!("CARGO_BIN_EXE_makeshack"))
            .env("HOME", temp.path())
            .env("PATH", format!("{}:/usr/bin:/bin", bin_dir.display()))
            .args(["apply", "--config", config.to_str().unwrap()])
            .args(extra)
            .output()
            .unwrap();
        let reloads = fs::read_to_string(&log).unwrap_or_default().lines().count();
        (out.status.code(), reloads)
    };

    assert_eq!(apply(1, &[]), (Some(1), 1), "a failed reload is an error");
    assert_eq!(
        apply(0, &[]),
        (Some(0), 2),
        "it is repeated without changes"
    );
    assert_eq!(apply(0, &["--no-reload"]), (Some(0), 2));
    assert_eq!(apply(0, &["--dry-run"]), (Some(0), 2));
}
