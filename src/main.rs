mod apply;
mod eject;

use serde::Deserialize;
use std::env;
use std::fs;
use std::path::PathBuf;
use std::process::{Command, ExitCode};

#[derive(Debug, Deserialize)]
struct PodmanContainer {
    #[serde(rename = "Id", default)]
    id: String,
    #[serde(rename = "Name", default)]
    name: String,
    #[serde(rename = "ImageName", default)]
    image_name: String,
    #[serde(rename = "State", default)]
    state: PodmanState,
}

#[derive(Debug, Deserialize, Default)]
struct PodmanState {
    #[serde(rename = "Status", default)]
    status: String,
    #[serde(rename = "Running", default)]
    running: bool,
    #[serde(rename = "Health", default)]
    health: Option<PodmanHealth>,
}

#[derive(Debug, Deserialize, Default)]
struct PodmanHealth {
    #[serde(rename = "Status", default)]
    status: String,
}

fn parse_containers_json(raw: &str) -> Result<Vec<PodmanContainer>, String> {
    serde_json::from_str::<Vec<PodmanContainer>>(raw)
        .map_err(|e| format!("failed to parse podman inspect JSON: {e}"))
}

fn parse_semver(version_output: &str) -> Option<(u32, u32, u32)> {
    let token = version_output
        .split_whitespace()
        .find(|t| t.chars().next().is_some_and(|c| c.is_ascii_digit()))?;
    let mut parts = token.split('.');
    let major = parts.next()?.parse().ok()?;
    let minor = parts.next()?.parse().ok()?;
    let patch = parts
        .next()
        .unwrap_or("0")
        .split(|c: char| !c.is_ascii_digit())
        .next()?
        .parse()
        .ok()?;
    Some((major, minor, patch))
}

fn cmd_check() -> ExitCode {
    let mut failed = false;

    // 1. Podman >= 5.4.0
    match Command::new("podman").arg("--version").output() {
        Ok(out) if out.status.success() => {
            let line = String::from_utf8_lossy(&out.stdout).trim().to_string();
            match parse_semver(&line) {
                Some(v) if v >= (5, 4, 0) => println!("OK   podman: {line}"),
                _ => {
                    println!("FAIL podman: {line} (requires >= 5.4.0; Ubuntu 26.04+ / Debian 13+)");
                    failed = true;
                }
            }
        }
        _ => {
            println!("FAIL podman: not found (install podman >= 5.4.0)");
            failed = true;
        }
    }

    // 2. pasta rootless networking binary
    match Command::new("pasta").arg("--version").output() {
        Ok(out) if out.status.success() => {
            let first = String::from_utf8_lossy(&out.stdout)
                .lines()
                .next()
                .unwrap_or("available")
                .trim()
                .to_string();
            println!("OK   pasta: {first}");
        }
        _ => {
            println!("FAIL pasta: not found (install passt)");
            failed = true;
        }
    }

    // 3. AppArmor / rootless netns canary
    match Command::new("podman")
        .args(["unshare", "--rootless-netns", "true"])
        .output()
    {
        Ok(out) if out.status.success() => println!("OK   netns: podman unshare --rootless-netns passed"),
        Ok(out) => {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            println!("FAIL netns: {err} (check AppArmor userns profile or kernel support)");
            failed = true;
        }
        Err(e) => {
            println!("FAIL netns: could not execute podman ({e})");
            failed = true;
        }
    }

    // 4. Unprivileged port start (informational/warn if > 80 for public 80/443)
    match fs::read_to_string("/proc/sys/net/ipv4/ip_unprivileged_port_start") {
        Ok(raw) => {
            let port: u32 = raw.trim().parse().unwrap_or(1024);
            if port <= 80 {
                println!("OK   ports: ip_unprivileged_port_start={port}");
            } else {
                println!("WARN ports: ip_unprivileged_port_start={port} (set <= 80 for rootless :80/:443)");
            }
        }
        Err(_) => println!("WARN ports: could not read ip_unprivileged_port_start"),
    }

    // 5. Systemd user lingering
    let user = env::var("USER").unwrap_or_default();
    match Command::new("loginctl")
        .args(["show-user", &user, "-p", "Linger", "--value"])
        .output()
    {
        Ok(out) if out.status.success() && String::from_utf8_lossy(&out.stdout).trim() == "yes" => {
            println!("OK   linger: enabled for {user}");
        }
        _ => {
            println!("WARN linger: not enabled (run: sudo loginctl enable-linger {user})");
        }
    }

    // 6. Backup tooling
    for (bin, args) in [("age", &["--version"][..]), ("rclone", &["version"][..])] {
        match Command::new(bin).args(args).output() {
            Ok(out) if out.status.success() => {
                let first = String::from_utf8_lossy(&out.stdout)
                    .lines()
                    .next()
                    .unwrap_or("")
                    .trim()
                    .to_string();
                println!("OK   {bin}: {first}");
            }
            _ => println!("WARN {bin}: not found (required for offsite backups)"),
        }
    }

    // 7. Backup readiness probes (OK / WARN only, never FAIL)
    let home = env::var("HOME").unwrap_or_default();
    let stack_dir = PathBuf::from(&home).join(".config/stack");
    for line in check_backup_files(&stack_dir) {
        println!("{line}");
    }

    let enabled_out = Command::new("systemctl")
        .args(["--user", "is-enabled", "stack-backup.timer"])
        .output();
    let active_out = Command::new("systemctl")
        .args(["--user", "is-active", "stack-backup.timer"])
        .output();
    let enabled_str = enabled_out
        .ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty());
    let active_str = active_out
        .ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty());
    println!(
        "{}",
        format_backup_timer_status(enabled_str.as_deref(), active_str.as_deref())
    );

    if failed {
        ExitCode::from(1)
    } else {
        ExitCode::SUCCESS
    }
}

fn check_backup_files(stack_dir: &std::path::Path) -> Vec<String> {
    ["backup.pub", "rclone.conf", "backup.env"]
        .into_iter()
        .map(|name| {
            let path = stack_dir.join(name);
            if path.is_file() {
                format!("OK   {name}: present ({})", path.display())
            } else {
                format!("WARN {name}: missing ({})", path.display())
            }
        })
        .collect()
}

fn format_backup_timer_status(enabled: Option<&str>, active: Option<&str>) -> String {
    let e = enabled.unwrap_or("unknown");
    let a = active.unwrap_or("unknown");
    if e == "enabled" && a == "active" {
        "OK   stack-backup.timer: enabled and active".to_string()
    } else {
        format!(
            "WARN stack-backup.timer: enabled={e} active={a} (enable with: systemctl --user enable --now stack-backup.timer)"
        )
    }
}

fn is_unit_not_found(stderr: &str) -> bool {
    let lower = stderr.to_ascii_lowercase();
    lower.contains("not found") || lower.contains("does not exist")
}

fn format_backup_failure(stderr: &str) -> String {
    let hint = "run: journalctl --user -u stack-backup.service -n 50 --no-pager";
    let trimmed = stderr.trim();
    if trimmed.is_empty() {
        format!("stack-backup.service failed ({hint})")
    } else {
        format!("{trimmed}\n{hint}")
    }
}

fn cmd_backup() -> ExitCode {
    let home = env::var("HOME").unwrap_or_default();
    let fallback_script = PathBuf::from(&home).join(".local/bin/stack-backup.sh");

    match Command::new("systemctl")
        .args(["--user", "start", "stack-backup.service"])
        .output()
    {
        Ok(out) if out.status.success() => ExitCode::SUCCESS,
        Ok(out) => {
            let stderr = String::from_utf8_lossy(&out.stderr);
            if is_unit_not_found(&stderr) && fallback_script.is_file() {
                match Command::new(&fallback_script).status() {
                    Ok(status) if status.success() => ExitCode::SUCCESS,
                    Ok(status) => {
                        eprintln!(
                            "error: {} exited with status {}",
                            fallback_script.display(),
                            status.code().unwrap_or(1)
                        );
                        ExitCode::from(1)
                    }
                    Err(e) => {
                        eprintln!("error: failed to run {}: {e}", fallback_script.display());
                        ExitCode::from(1)
                    }
                }
            } else {
                eprintln!("{}", format_backup_failure(&stderr));
                ExitCode::from(1)
            }
        }
        Err(e) => {
            eprintln!("error: failed to run systemctl: {e}");
            ExitCode::from(1)
        }
    }
}

fn parse_ps_ids(raw: &str) -> Vec<String> {
    raw.lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .collect()
}

fn load_container_names_from_config(path: &std::path::Path) -> Result<Vec<String>, String> {
    let raw = fs::read_to_string(path)
        .map_err(|e| format!("failed to read {}: {e}", path.display()))?;
    let ir = apply::parse_stack(&raw)
        .map_err(|e| format!("failed to parse {}: {e}", path.display()))?;
    Ok(ir.container_names())
}

fn filter_containers_by_name(
    containers: Vec<PodmanContainer>,
    names: &[String],
) -> Vec<PodmanContainer> {
    containers
        .into_iter()
        .filter(|c| {
            let trimmed = c.name.trim_start_matches('/');
            names.iter().any(|n| n == trimmed)
        })
        .collect()
}

fn cmd_status(config: Option<PathBuf>, fixture: Option<PathBuf>) -> ExitCode {
    let configured_names = match &config {
        Some(path) => match load_container_names_from_config(path) {
            Ok(names) => Some(names),
            Err(e) => {
                eprintln!("error: {e}");
                return ExitCode::from(2);
            }
        },
        None => {
            let default_cfg = PathBuf::from("makeshack.toml");
            if fixture.is_none() && default_cfg.exists() {
                match load_container_names_from_config(&default_cfg) {
                    Ok(names) => Some(names),
                    Err(e) => {
                        eprintln!("error: {e}");
                        return ExitCode::from(2);
                    }
                }
            } else {
                None
            }
        }
    };

    let raw = match fixture {
        Some(path) => match fs::read_to_string(&path) {
            Ok(s) => s,
            Err(e) => {
                eprintln!("error reading fixture {}: {e}", path.display());
                return ExitCode::from(2);
            }
        },
        None => {
            let targets = match &configured_names {
                Some(names) => names.clone(),
                None => match Command::new("podman").args(["ps", "-aq"]).output() {
                    Ok(out) if out.status.success() => {
                        parse_ps_ids(&String::from_utf8_lossy(&out.stdout))
                    }
                    Ok(out) => {
                        eprintln!(
                            "podman ps failed: {}",
                            String::from_utf8_lossy(&out.stderr).trim()
                        );
                        return ExitCode::from(2);
                    }
                    Err(e) => {
                        eprintln!("failed to run podman: {e}");
                        return ExitCode::from(2);
                    }
                },
            };

            if targets.is_empty() {
                println!("No containers found");
                return ExitCode::SUCCESS;
            }

            let mut cmd = Command::new("podman");
            cmd.arg("inspect").args(&targets);
            match cmd.output() {
                Ok(out) if out.status.success() => String::from_utf8_lossy(&out.stdout).to_string(),
                Ok(out) => {
                    eprintln!(
                        "podman inspect failed: {}",
                        String::from_utf8_lossy(&out.stderr).trim()
                    );
                    return ExitCode::from(2);
                }
                Err(e) => {
                    eprintln!("failed to run podman: {e}");
                    return ExitCode::from(2);
                }
            }
        }
    };

    let mut containers = match parse_containers_json(&raw) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("{e}");
            return ExitCode::from(2);
        }
    };

    if let Some(names) = &configured_names {
        containers = filter_containers_by_name(containers, names);
    }

    if containers.is_empty() {
        println!("No containers found");
        return ExitCode::SUCCESS;
    }

    for c in &containers {
        let name = c.name.trim_start_matches('/');
        let health = c
            .state
            .health
            .as_ref()
            .map(|h| h.status.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("none");
        let short_id: String = c.id.chars().take(12).collect();
        println!(
            "{name:<10} status={:<10} running={:<5} health={health:<8} image={} id={short_id}",
            c.state.status, c.state.running, c.image_name
        );
    }

    ExitCode::SUCCESS
}

fn main() -> ExitCode {
    let mut args = env::args().skip(1);
    match args.next().as_deref() {
        Some("check") => cmd_check(),
        Some("status") => {
            let mut config = None;
            let mut fixture = None;
            while let Some(arg) = args.next() {
                match arg.as_str() {
                    "--config" => {
                        if let Some(v) = args.next() {
                            config = Some(PathBuf::from(v));
                        }
                    }
                    "--fixture" => {
                        if let Some(v) = args.next() {
                            fixture = Some(PathBuf::from(v));
                        }
                    }
                    other => {
                        eprintln!("unknown status flag: {other}");
                        return ExitCode::from(2);
                    }
                }
            }
            cmd_status(config, fixture)
        }
        Some("apply") => {
            let home = env::var("HOME").unwrap_or_default();
            let mut config = PathBuf::from("makeshack.toml");
            let mut systemd_dir = PathBuf::from(&home).join(".config/containers/systemd");
            let mut stack_dir = PathBuf::from(&home).join(".config/stack");
            let mut dry_run = false;
            let mut force = false;
            let mut reload = true;

            while let Some(arg) = args.next() {
                match arg.as_str() {
                    "--config" => {
                        if let Some(v) = args.next() {
                            config = PathBuf::from(v);
                        }
                    }
                    "--systemd-dir" => {
                        if let Some(v) = args.next() {
                            systemd_dir = PathBuf::from(v);
                            reload = false;
                        }
                    }
                    "--stack-dir" => {
                        if let Some(v) = args.next() {
                            stack_dir = PathBuf::from(v);
                        }
                    }
                    "--dry-run" => dry_run = true,
                    "--force" => force = true,
                    "--no-reload" => reload = false,
                    other => {
                        eprintln!("unknown apply flag: {other}");
                        return ExitCode::from(2);
                    }
                }
            }

            match apply::run_apply(&config, &systemd_dir, &stack_dir, dry_run, force, reload) {
                Ok(()) => ExitCode::SUCCESS,
                Err(e) => {
                    eprintln!("error: {e}");
                    ExitCode::from(1)
                }
            }
        }
        Some("eject") => {
            let home = env::var("HOME").unwrap_or_default();
            let mut systemd_dir = PathBuf::from(&home).join(".config/containers/systemd");
            let mut stack_dir = PathBuf::from(&home).join(".config/stack");
            let mut dry_run = false;

            while let Some(arg) = args.next() {
                match arg.as_str() {
                    "--systemd-dir" => {
                        if let Some(v) = args.next() {
                            systemd_dir = PathBuf::from(v);
                        }
                    }
                    "--stack-dir" => {
                        if let Some(v) = args.next() {
                            stack_dir = PathBuf::from(v);
                        }
                    }
                    "--dry-run" => dry_run = true,
                    other => {
                        eprintln!("unknown eject flag: {other}");
                        return ExitCode::from(2);
                    }
                }
            }

            match eject::run_eject(&systemd_dir, &stack_dir, dry_run) {
                Ok(_) => ExitCode::SUCCESS,
                Err(e) => {
                    eprintln!("error: {e}");
                    ExitCode::from(1)
                }
            }
        }
        Some("backup") => cmd_backup(),
        _ => {
            eprintln!(
                "usage: makeshack <check|status [--config <path>] [--fixture <path>]|apply [--config <path>] [--dry-run] [--force] [--no-reload]|eject [--dry-run]|backup>"
            );
            ExitCode::from(2)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_podman_5x_fixture() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/podman_inspect_5x.json");
        let raw = fs::read_to_string(&path).expect("fixture should be readable");
        let containers = parse_containers_json(&raw).expect("fixture should parse");
        assert!(!containers.is_empty());

        let names: Vec<&str> = containers
            .iter()
            .map(|c| c.name.trim_start_matches('/'))
            .collect();
        for expected in ["postgres", "rails", "caddy"] {
            assert!(
                names.contains(&expected),
                "missing {expected} in fixture; got {names:?}"
            );
        }
    }

    #[test]
    fn parses_ps_aq_output_and_handles_empty() {
        assert_eq!(parse_ps_ids(""), Vec::<String>::new());
        assert_eq!(parse_ps_ids("  \n\t\n"), Vec::<String>::new());
        assert_eq!(
            parse_ps_ids("abc123\ndef456\n"),
            vec!["abc123".to_string(), "def456".to_string()]
        );
    }

    #[test]
    fn loads_container_names_from_legacy_and_generalized_configs() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));

        let legacy_names = load_container_names_from_config(&root.join("makeshack.toml"))
            .expect("legacy config should load");
        assert_eq!(legacy_names, vec!["postgres", "rails", "caddy"]);

        let gen_names = load_container_names_from_config(
            &root.join("tests/fixtures/generalized/makeshack.toml"),
        )
        .expect("generalized config should load");
        assert_eq!(gen_names, vec!["api", "db", "caddy"]);

        let static_names = load_container_names_from_config(
            &root.join("tests/fixtures/static_site/makeshack.toml"),
        )
        .expect("static site config should load");
        assert_eq!(static_names, vec!["caddy"]);
    }

    #[test]
    fn filters_podman_5x_fixture_by_config_services() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
        let raw = fs::read_to_string(root.join("tests/fixtures/podman_inspect_5x.json"))
            .expect("fixture should be readable");

        let static_names = load_container_names_from_config(
            &root.join("tests/fixtures/static_site/makeshack.toml"),
        )
        .expect("static site config should load");
        let parsed = parse_containers_json(&raw).expect("fixture should parse");
        let filtered = filter_containers_by_name(parsed, &static_names);
        assert_eq!(filtered.len(), 1);
        assert_eq!(filtered[0].name.trim_start_matches('/'), "caddy");

        let gen_names = load_container_names_from_config(
            &root.join("tests/fixtures/generalized/makeshack.toml"),
        )
        .expect("generalized config should load");
        let parsed = parse_containers_json(&raw).expect("fixture should parse");
        let filtered = filter_containers_by_name(parsed, &gen_names);
        let got: Vec<&str> = filtered
            .iter()
            .map(|c| c.name.trim_start_matches('/'))
            .collect();
        assert_eq!(got, vec!["caddy"]);
    }

    #[test]
    fn parses_podman_semver() {
        assert_eq!(parse_semver("podman version 5.4.2"), Some((5, 4, 2)));
        assert_eq!(parse_semver("podman version 5.8.1-dev"), Some((5, 8, 1)));
    }

    #[test]
    fn checks_backup_readiness_files_ok_and_warn() {
        let dir = env::temp_dir().join(format!("makeshack-backup-check-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp dir");

        let missing = check_backup_files(&dir);
        assert_eq!(missing.len(), 3);
        for line in &missing {
            assert!(line.starts_with("WARN "), "expected WARN, got: {line}");
        }

        fs::write(dir.join("backup.pub"), "age1test\n").expect("write backup.pub");
        fs::write(dir.join("rclone.conf"), "[backups]\n").expect("write rclone.conf");
        let mixed = check_backup_files(&dir);
        assert!(mixed[0].starts_with("OK   backup.pub: present"));
        assert!(mixed[1].starts_with("OK   rclone.conf: present"));
        assert!(mixed[2].starts_with("WARN backup.env: missing"));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn formats_backup_timer_status_ok_and_warn() {
        let ok = format_backup_timer_status(Some("enabled"), Some("active"));
        assert_eq!(ok, "OK   stack-backup.timer: enabled and active");

        let disabled = format_backup_timer_status(Some("disabled"), Some("inactive"));
        assert!(disabled.starts_with("WARN stack-backup.timer:"));
        assert!(disabled.contains("enabled=disabled"));
        assert!(disabled.contains("active=inactive"));

        let unknown = format_backup_timer_status(None, None);
        assert!(unknown.starts_with("WARN stack-backup.timer:"));
        assert!(unknown.contains("enabled=unknown"));
        assert!(unknown.contains("active=unknown"));
    }

    #[test]
    fn detects_missing_unit_and_formats_backup_failure() {
        assert!(is_unit_not_found(
            "Failed to start stack-backup.service: Unit stack-backup.service not found."
        ));
        assert!(is_unit_not_found("Unit stack-backup.service does not exist."));
        assert!(!is_unit_not_found(
            "Job for stack-backup.service failed because the control process exited with error code."
        ));

        let msg = format_backup_failure("Job failed");
        assert!(msg.contains("Job failed"));
        assert!(msg.contains("journalctl --user -u stack-backup.service -n 50 --no-pager"));

        let empty_msg = format_backup_failure("   ");
        assert!(empty_msg.contains("journalctl --user -u stack-backup.service -n 50 --no-pager"));
    }
}