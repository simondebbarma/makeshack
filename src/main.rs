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

    if failed {
        ExitCode::from(1)
    } else {
        ExitCode::SUCCESS
    }
}

fn cmd_status(fixture: Option<PathBuf>) -> ExitCode {
    let raw = match fixture {
        Some(path) => match fs::read_to_string(&path) {
            Ok(s) => s,
            Err(e) => {
                eprintln!("error reading fixture {}: {e}", path.display());
                return ExitCode::from(2);
            }
        },
        None => match Command::new("podman")
            .args(["inspect", "postgres", "rails", "caddy"])
            .output()
        {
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
        },
    };

    let containers = match parse_containers_json(&raw) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("{e}");
            return ExitCode::from(2);
        }
    };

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
            let mut fixture = None;
            while let Some(arg) = args.next() {
                if arg == "--fixture" {
                    fixture = args.next().map(PathBuf::from);
                }
            }
            cmd_status(fixture)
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
        _ => {
            eprintln!(
                "usage: makeshack <check|status [--fixture <path>]|apply [--config <path>] [--dry-run] [--force] [--no-reload]|eject [--dry-run]>"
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
    fn parses_podman_semver() {
        assert_eq!(parse_semver("podman version 5.4.2"), Some((5, 4, 2)));
        assert_eq!(parse_semver("podman version 5.8.1-dev"), Some((5, 8, 1)));
    }
}