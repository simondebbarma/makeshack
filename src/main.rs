mod apply;
mod backup;
mod eject;
mod init;
mod ui;

use serde::Deserialize;
use std::env;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::PathBuf;
use std::process::{Command, ExitCode, Stdio};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use ui::{human_duration, Style};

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

const USAGE: &str = "\
usage: makeshack <command> [options]

commands:
  check    Check host prerequisites and backup readiness
  init     Scaffold makeshack.toml (and welcome page for static-site)
  status   Show status of configured containers
  apply    Render Quadlets, Caddyfile, and backup units/spec from makeshack.toml
  eject    Remove `# managed-by: makeshack` headers with no restarts
  backup   Trigger stack-backup.service (or ~/.local/bin/stack-backup.sh if not installed)

options:
  -h, --help     Print help
  -V, --version  Print version

Run `makeshack <command> --help` for command-specific options.";

const USAGE_CHECK: &str = "\
usage: makeshack check [options]

Check host prerequisites and backup readiness.

options:
  -h, --help  Print help";

const USAGE_INIT: &str = "\
usage: makeshack init [options]

Scaffold makeshack.toml (and index.html for static-site).

options:
      --template <name>   Template: static-site, app, app-db, multi-app
      --dir <path>        Target directory for makeshack.toml
      --site-dir <path>   Target directory for static-site index.html
      --force             Overwrite existing files or symlinks
  -h, --help              Print help";

const USAGE_STATUS: &str = "\
usage: makeshack status [options]

Show status of containers from makeshack.toml (or all containers if absent).

options:
      --config <path>   Path to makeshack.toml
      --fixture <path>  Read podman inspect JSON from a file
  -h, --help            Print help";

const USAGE_APPLY: &str = "\
usage: makeshack apply [options]

Render Quadlets, Caddyfile, and backup units/spec from makeshack.toml.

options:
      --config <path>            Path to makeshack.toml (default: makeshack.toml)
      --systemd-dir <path>       Output directory for Quadlet units (requires --stack-dir; disables reload)
      --stack-dir <path>         Output directory for stack config files (requires --systemd-dir)
      --user-systemd-dir <path>  Output directory for backup user units (requires --systemd-dir and --stack-dir; required with [backup]; disables reload)
      --dry-run                  Show planned changes without writing files
      --force                    Overwrite unmanaged files or symlinks
      --no-reload                Do not run systemctl --user daemon-reload
  -h, --help                     Print help";

const USAGE_EJECT: &str = "\
usage: makeshack eject [options]

Remove `# managed-by: makeshack` headers with no container restarts.

options:
      --systemd-dir <path>       Directory containing Quadlet units
      --stack-dir <path>         Directory containing stack config files
      --user-systemd-dir <path>  Directory containing backup user units
      --dry-run                  Show files that would be ejected without editing
  -h, --help                     Print help";

const USAGE_BACKUP: &str = "\
usage: makeshack backup [options]

Trigger stack-backup.service (or ~/.local/bin/stack-backup.sh if not installed).

options:
  -v, --verbose  Stream journal output while backup runs
  -h, --help     Print help";

const VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Debug, PartialEq, Eq)]
enum CliAction<T> {
    Run(T),
    Help,
}

fn resolve_current_user() -> Option<String> {
    if let Some(user) = non_empty_env("USER") {
        return Some(user);
    }
    Command::new("id")
        .arg("-un")
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty())
}

fn non_empty_env(name: &str) -> Option<String> {
    env::var(name).ok().filter(|v| !v.is_empty())
}

fn resolve_dir(
    explicit: Option<PathBuf>,
    home: Option<&str>,
    suffix: &str,
) -> Result<PathBuf, String> {
    if let Some(dir) = explicit {
        return Ok(dir);
    }
    let home = home
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "HOME is not set or empty".to_string())?;
    Ok(PathBuf::from(home).join(suffix))
}

#[derive(Debug, PartialEq, Eq)]
struct ApplyDirs {
    systemd_dir: PathBuf,
    stack_dir: PathBuf,
    user_systemd_dir: Option<PathBuf>,
}

fn resolve_apply_dirs(
    systemd_dir: Option<PathBuf>,
    stack_dir: Option<PathBuf>,
    user_systemd_dir: Option<PathBuf>,
    home: Option<&str>,
    backup_enabled: bool,
) -> Result<ApplyDirs, String> {
    match (systemd_dir, stack_dir, user_systemd_dir) {
        (Some(sd), Some(st), usd) => {
            if backup_enabled && usd.is_none() {
                return Err(
                    "--user-systemd-dir is required alongside --systemd-dir and --stack-dir when [backup] is enabled (so staged runs never touch $HOME/.config/systemd/user)"
                        .to_string(),
                );
            }
            Ok(ApplyDirs {
                systemd_dir: sd,
                stack_dir: st,
                user_systemd_dir: usd,
            })
        }
        (None, None, None) => {
            let sd = resolve_dir(None, home, ".config/containers/systemd")?;
            let st = resolve_dir(None, home, ".config/stack")?;
            let usd = resolve_dir(None, home, ".config/systemd/user")?;
            Ok(ApplyDirs {
                systemd_dir: sd,
                stack_dir: st,
                user_systemd_dir: Some(usd),
            })
        }
        (None, None, Some(_)) => Err(
            "--user-systemd-dir must be provided together with --systemd-dir and --stack-dir (or omit all three to use defaults under $HOME)"
                .to_string(),
        ),
        (Some(_), None, _) | (None, Some(_), _) => Err(
            "--systemd-dir and --stack-dir must be provided together (or omit both to use defaults under $HOME)"
                .to_string(),
        ),
    }
}

fn resolve_eject_dirs(
    systemd_dir: Option<PathBuf>,
    stack_dir: Option<PathBuf>,
    user_systemd_dir: Option<PathBuf>,
    home: Option<&str>,
) -> Result<Vec<PathBuf>, String> {
    if systemd_dir.is_none() && stack_dir.is_none() && user_systemd_dir.is_none() {
        return Ok(vec![
            resolve_dir(None, home, ".config/containers/systemd")?,
            resolve_dir(None, home, ".config/stack")?,
            resolve_dir(None, home, ".config/systemd/user")?,
        ]);
    }
    let mut dirs = Vec::new();
    if let Some(sd) = systemd_dir {
        dirs.push(sd);
    }
    if let Some(st) = stack_dir {
        dirs.push(st);
    }
    if let Some(usd) = user_systemd_dir {
        dirs.push(usd);
    }
    Ok(dirs)
}

fn next_flag_value<I>(args: &mut I, flag: &str) -> Result<PathBuf, String>
where
    I: Iterator<Item = String>,
{
    match args.next() {
        Some(v) if !v.is_empty() => Ok(PathBuf::from(v)),
        _ => Err(format!("missing value for {flag}")),
    }
}

fn split_flag(arg: &str) -> (&str, Option<&str>) {
    match arg.split_once('=') {
        Some((flag, value)) => (flag, Some(value)),
        None => (arg, None),
    }
}

fn flag_value<I>(args: &mut I, flag: &str, inline: Option<&str>) -> Result<PathBuf, String>
where
    I: Iterator<Item = String>,
{
    match inline {
        Some(v) if !v.is_empty() => Ok(PathBuf::from(v)),
        Some(_) => Err(format!("missing value for {flag}")),
        None => next_flag_value(args, flag),
    }
}

fn reject_unexpected_arg(cmd: &str, arg: &str) -> String {
    if arg.starts_with('-') {
        format!("unknown {cmd} flag: {arg}")
    } else {
        format!("unexpected positional argument '{arg}'")
    }
}

fn parse_check_args<I>(mut args: I) -> Result<CliAction<()>, String>
where
    I: Iterator<Item = String>,
{
    if let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => return Ok(CliAction::Help),
            other => return Err(reject_unexpected_arg("check", other)),
        }
    }
    Ok(CliAction::Run(()))
}

fn parse_init_args<I>(mut args: I) -> Result<CliAction<init::InitArgs>, String>
where
    I: Iterator<Item = String>,
{
    let mut parsed = init::InitArgs::default();
    while let Some(arg) = args.next() {
        let (flag, inline) = split_flag(&arg);
        match (flag, inline) {
            ("-h" | "--help", None) => return Ok(CliAction::Help),
            ("--template", val) => {
                let raw = flag_value(&mut args, "--template", val)?;
                let raw_str = raw
                    .to_str()
                    .ok_or_else(|| "template name must be valid UTF-8".to_string())?;
                parsed.template = init::Template::parse(raw_str)?;
            }
            ("--dir", val) => parsed.dir = Some(flag_value(&mut args, "--dir", val)?),
            ("--site-dir", val) => {
                parsed.site_dir = Some(flag_value(&mut args, "--site-dir", val)?)
            }
            ("--force", None) => parsed.force = true,
            _ if arg.starts_with('-') => return Err(format!("unknown init flag: {arg}")),
            _ => {
                return Err(format!(
                    "unexpected positional argument '{arg}' (use --dir <path> instead)"
                ))
            }
        }
    }
    Ok(CliAction::Run(parsed))
}

#[derive(Debug, Default, PartialEq, Eq)]
struct StatusArgs {
    config: Option<PathBuf>,
    fixture: Option<PathBuf>,
}

fn parse_status_args<I>(mut args: I) -> Result<CliAction<StatusArgs>, String>
where
    I: Iterator<Item = String>,
{
    let mut parsed = StatusArgs::default();
    while let Some(arg) = args.next() {
        let (flag, inline) = split_flag(&arg);
        match (flag, inline) {
            ("-h" | "--help", None) => return Ok(CliAction::Help),
            ("--config", val) => parsed.config = Some(flag_value(&mut args, "--config", val)?),
            ("--fixture", val) => parsed.fixture = Some(flag_value(&mut args, "--fixture", val)?),
            _ => return Err(reject_unexpected_arg("status", &arg)),
        }
    }
    Ok(CliAction::Run(parsed))
}

#[derive(Debug, PartialEq, Eq)]
struct ApplyArgs {
    config: PathBuf,
    systemd_dir: Option<PathBuf>,
    stack_dir: Option<PathBuf>,
    user_systemd_dir: Option<PathBuf>,
    dry_run: bool,
    force: bool,
    reload: bool,
}

fn parse_apply_args<I>(mut args: I) -> Result<CliAction<ApplyArgs>, String>
where
    I: Iterator<Item = String>,
{
    let mut parsed = ApplyArgs {
        config: PathBuf::from("makeshack.toml"),
        systemd_dir: None,
        stack_dir: None,
        user_systemd_dir: None,
        dry_run: false,
        force: false,
        reload: true,
    };
    while let Some(arg) = args.next() {
        let (flag, inline) = split_flag(&arg);
        match (flag, inline) {
            ("-h" | "--help", None) => return Ok(CliAction::Help),
            ("--config", val) => parsed.config = flag_value(&mut args, "--config", val)?,
            ("--systemd-dir", val) => {
                parsed.systemd_dir = Some(flag_value(&mut args, "--systemd-dir", val)?);
                parsed.reload = false;
            }
            ("--stack-dir", val) => {
                parsed.stack_dir = Some(flag_value(&mut args, "--stack-dir", val)?)
            }
            ("--user-systemd-dir", val) => {
                parsed.user_systemd_dir = Some(flag_value(&mut args, "--user-systemd-dir", val)?);
                parsed.reload = false;
            }
            ("--dry-run", None) => parsed.dry_run = true,
            ("--force", None) => parsed.force = true,
            ("--no-reload", None) => parsed.reload = false,
            _ => return Err(reject_unexpected_arg("apply", &arg)),
        }
    }
    Ok(CliAction::Run(parsed))
}

#[derive(Debug, Default, PartialEq, Eq)]
struct EjectArgs {
    systemd_dir: Option<PathBuf>,
    stack_dir: Option<PathBuf>,
    user_systemd_dir: Option<PathBuf>,
    dry_run: bool,
}

fn parse_eject_args<I>(mut args: I) -> Result<CliAction<EjectArgs>, String>
where
    I: Iterator<Item = String>,
{
    let mut parsed = EjectArgs::default();
    while let Some(arg) = args.next() {
        let (flag, inline) = split_flag(&arg);
        match (flag, inline) {
            ("-h" | "--help", None) => return Ok(CliAction::Help),
            ("--systemd-dir", val) => {
                parsed.systemd_dir = Some(flag_value(&mut args, "--systemd-dir", val)?);
            }
            ("--stack-dir", val) => {
                parsed.stack_dir = Some(flag_value(&mut args, "--stack-dir", val)?)
            }
            ("--user-systemd-dir", val) => {
                parsed.user_systemd_dir = Some(flag_value(&mut args, "--user-systemd-dir", val)?);
            }
            ("--dry-run", None) => parsed.dry_run = true,
            _ => return Err(reject_unexpected_arg("eject", &arg)),
        }
    }
    Ok(CliAction::Run(parsed))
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

fn print_check_line(style: &Style, line: &str, warn_count: &mut usize) {
    if let Some(rest) = line.strip_prefix("OK   ") {
        println!("{}", style.ok("", rest));
    } else if let Some(rest) = line.strip_prefix("WARN ") {
        *warn_count += 1;
        println!("{}", style.warn("", rest));
    } else if let Some(rest) = line.strip_prefix("FAIL ") {
        println!("{}", style.fail("", rest));
    } else {
        println!("{line}");
    }
}

fn format_check_summary(failed_count: usize, warn_count: usize) -> String {
    if failed_count > 0 {
        let noun = if failed_count == 1 { "check" } else { "checks" };
        format!(
            "{failed_count} {noun} failed — fix items marked above and re-run `makeshack check`."
        )
    } else if warn_count == 0 {
        "All core checks passed.".to_string()
    } else {
        let noun = if warn_count == 1 {
            "warning"
        } else {
            "warnings"
        };
        format!("All core checks passed ({warn_count} {noun}).")
    }
}

fn format_netns_error(stderr: &str) -> String {
    let trimmed = stderr.trim();
    if trimmed.contains("kill network process: permission denied") {
        format!(
            "{trimmed}\n  hint: AppArmor profile /etc/apparmor.d/usr.bin.pasta is likely missing `signal (receive) peer=podman,`.\n  Add it inside the pasta profile block, then run: sudo apparmor_parser -r /etc/apparmor.d/usr.bin.pasta\n  See docs/quirks.md (note: Ubuntu 26.04.1 has no local/usr.bin.pasta include)."
        )
    } else {
        format!("{trimmed} (check AppArmor userns profile or kernel support)")
    }
}

fn cmd_check() -> ExitCode {
    let style = Style::stdout();
    let mut failed_count = 0usize;
    let mut warn_count = 0usize;

    // 1. Podman >= 5.4.0
    match Command::new("podman").arg("--version").output() {
        Ok(out) if out.status.success() => {
            let line = String::from_utf8_lossy(&out.stdout).trim().to_string();
            match parse_semver(&line) {
                Some(v) if v >= (5, 4, 0) => println!("{}", style.ok("podman:", &line)),
                _ => {
                    println!(
                        "{}",
                        style.fail(
                            "podman:",
                            &format!("{line} (requires >= 5.4.0; Ubuntu 26.04+ / Debian 13+)")
                        )
                    );
                    failed_count += 1;
                }
            }
        }
        _ => {
            println!(
                "{}",
                style.fail("podman:", "not found (install podman >= 5.4.0)")
            );
            failed_count += 1;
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
            println!("{}", style.ok("pasta:", &first));
        }
        _ => {
            println!("{}", style.fail("pasta:", "not found (install passt)"));
            failed_count += 1;
        }
    }

    // 3. AppArmor / rootless netns canary
    match Command::new("podman")
        .args(["unshare", "--rootless-netns", "true"])
        .output()
    {
        Ok(out) if out.status.success() => {
            println!(
                "{}",
                style.ok("netns:", "podman unshare --rootless-netns passed")
            );
        }
        Ok(out) => {
            let err = String::from_utf8_lossy(&out.stderr);
            println!("{}", style.fail("netns:", &format_netns_error(&err)));
            failed_count += 1;
        }
        Err(e) => {
            println!(
                "{}",
                style.fail("netns:", &format!("could not execute podman ({e})"))
            );
            failed_count += 1;
        }
    }

    // 4. Unprivileged port start (informational/warn if > 80 for public 80/443)
    match fs::read_to_string("/proc/sys/net/ipv4/ip_unprivileged_port_start") {
        Ok(raw) => {
            let port: u32 = raw.trim().parse().unwrap_or(1024);
            if port <= 80 {
                println!(
                    "{}",
                    style.ok("ports:", &format!("ip_unprivileged_port_start={port}"))
                );
            } else {
                warn_count += 1;
                println!(
                    "{}",
                    style.warn(
                        "ports:",
                        &format!(
                            "ip_unprivileged_port_start={port} (set <= 80 for rootless :80/:443)"
                        )
                    )
                );
            }
        }
        Err(_) => {
            warn_count += 1;
            println!(
                "{}",
                style.warn("ports:", "could not read ip_unprivileged_port_start")
            );
        }
    }

    // 5. Systemd user lingering
    match resolve_current_user() {
        Some(user) => match Command::new("loginctl")
            .args(["show-user", &user, "-p", "Linger", "--value"])
            .output()
        {
            Ok(out)
                if out.status.success() && String::from_utf8_lossy(&out.stdout).trim() == "yes" =>
            {
                println!("{}", style.ok("linger:", &format!("enabled for {user}")));
            }
            _ => {
                warn_count += 1;
                println!(
                    "{}",
                    style.warn(
                        "linger:",
                        &format!("not enabled (run: sudo loginctl enable-linger {user})")
                    )
                );
            }
        },
        None => {
            warn_count += 1;
            println!(
                "{}",
                style.warn(
                    "linger:",
                    "could not determine user (USER is unset and `id -un` failed)"
                )
            );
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
                println!("{}", style.ok(&format!("{bin}:"), &first));
            }
            _ => {
                warn_count += 1;
                println!(
                    "{}",
                    style.warn(
                        &format!("{bin}:"),
                        "not found (required for offsite backups)"
                    )
                );
            }
        }
    }

    // 7. Backup readiness probes (OK / WARN only, never FAIL)
    match non_empty_env("HOME") {
        Some(home) => {
            let home_path = PathBuf::from(home);
            let stack_dir = home_path.join(".config/stack");
            for line in check_backup_files(&stack_dir) {
                print_check_line(&style, &line, &mut warn_count);
            }
            if let Some(spec_line) = backup::check_backup_spec(&stack_dir) {
                print_check_line(&style, &spec_line, &mut warn_count);
            }
            let runner_path = home_path.join(".local/bin/stack-backup.sh");
            let runner_line = backup::check_backup_runner(&runner_path);
            print_check_line(&style, &runner_line, &mut warn_count);
        }
        None => {
            warn_count += 1;
            println!(
                "{}",
                style.warn("backup files:", "skipped (HOME is not set or empty)")
            );
        }
    }

    let enabled_out = Command::new("systemctl")
        .env("LC_ALL", "C")
        .args(["--user", "is-enabled", "stack-backup.timer"])
        .output();
    let active_out = Command::new("systemctl")
        .env("LC_ALL", "C")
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
    let timer_line = format_backup_timer_status(enabled_str.as_deref(), active_str.as_deref());
    print_check_line(&style, &timer_line, &mut warn_count);

    let last_run = Command::new("systemctl")
        .env("LC_ALL", "C")
        .args([
            "--user",
            "show",
            "stack-backup.service",
            "--property=LoadState,ActiveState,Result,ExecMainExitTimestamp",
        ])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned());
    if let Some(line) = last_run.as_deref().and_then(format_last_backup_status) {
        print_check_line(&style, &line, &mut warn_count);
    }

    let summary = format_check_summary(failed_count, warn_count);
    let styled_summary = if failed_count > 0 {
        style.red(&summary)
    } else if warn_count > 0 {
        style.yellow(&summary)
    } else {
        style.green(&summary)
    };
    println!("\n{styled_summary}");

    if failed_count > 0 {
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
    } else if e == "not-found" {
        "WARN stack-backup.timer: not installed (optional; add [backup] to makeshack.toml and run makeshack apply)"
            .to_string()
    } else {
        format!(
            "WARN stack-backup.timer: enabled={e} active={a} (enable with: systemctl --user enable --now stack-backup.timer)"
        )
    }
}

/// The result of the last backup, from `systemctl show stack-backup.service`.
/// systemd forgets it at a reboot, and a successful one also while the timer is
/// off. `None` when there is no such unit.
fn format_last_backup_status(show: &str) -> Option<String> {
    let property = |name: &str| {
        show.lines()
            .find_map(|l| l.strip_prefix(name)?.strip_prefix('='))
            .unwrap_or("")
            .trim()
    };
    if property("LoadState") != "loaded" {
        return None;
    }
    let result = property("Result");
    let finished = property("ExecMainExitTimestamp");
    let when = if finished.is_empty() {
        String::new()
    } else {
        format!(" on {finished}")
    };
    Some(if property("ActiveState") == "activating" {
        "OK   stack-backup.service: a backup is running now".to_string()
    } else if result != "success" {
        format!(
            "WARN stack-backup.service: the last backup failed{when} ({result}; see: journalctl --user -u stack-backup.service -n 50 --no-pager)"
        )
    } else if finished.is_empty() {
        "OK   stack-backup.service: no result yet (systemd keeps it while the timer is on, until a reboot)"
            .to_string()
    } else {
        format!("OK   stack-backup.service: the last backup succeeded{when}")
    })
}

fn is_unit_not_found(stderr: &str) -> bool {
    let lower = stderr.to_ascii_lowercase();
    lower.contains("unit stack-backup.service")
        && (lower.contains("not found")
            || lower.contains("not loaded")
            || lower.contains("does not exist"))
}

fn format_backup_failure(stderr: &str) -> String {
    let hint = if is_unit_not_found(stderr) {
        "stack-backup.service is not installed; set up backup units or install ~/.local/bin/stack-backup.sh (see README backup setup)"
    } else {
        "run: journalctl --user -u stack-backup.service -n 50 --no-pager"
    };
    let trimmed = stderr.trim();
    if trimmed.is_empty() {
        format!("stack-backup.service failed ({hint})")
    } else {
        format!("{trimmed}\n{hint}")
    }
}

#[derive(Debug, Default, PartialEq, Eq)]
struct BackupArgs {
    verbose: bool,
}

fn parse_backup_args<I>(args: I) -> Result<CliAction<BackupArgs>, String>
where
    I: Iterator<Item = String>,
{
    let mut parsed = BackupArgs::default();
    for arg in args {
        match arg.as_str() {
            "-h" | "--help" => return Ok(CliAction::Help),
            "--verbose" | "-v" => parsed.verbose = true,
            other => return Err(reject_unexpected_arg("backup", other)),
        }
    }
    Ok(CliAction::Run(parsed))
}

fn format_backup_progress(elapsed_secs: u64) -> String {
    format!(
        "Running stack-backup.service... {}",
        human_duration(elapsed_secs)
    )
}

fn print_backup_journal_tail(lines: &str) {
    match Command::new("journalctl")
        .args([
            "--user",
            "-u",
            "stack-backup.service",
            "-n",
            lines,
            "--no-pager",
        ])
        .output()
    {
        Ok(out) if out.status.success() => {
            let body = String::from_utf8_lossy(&out.stdout);
            let trimmed = body.trim();
            if !trimmed.is_empty() {
                eprintln!("--- last {lines} lines of stack-backup.service ---");
                eprintln!("{trimmed}");
            }
        }
        _ => {}
    }
}

fn run_backup_fallback_script(fallback_script: &std::path::Path, verbose: bool) -> ExitCode {
    let mut cmd = Command::new(fallback_script);
    if verbose {
        cmd.env("MAKESHACK_VERBOSE", "1");
    }
    match cmd.status() {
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
}

fn parse_journal_cursor_line(line: &str) -> Option<&str> {
    let trimmed = line.trim();
    trimmed
        .strip_prefix("-- cursor:")
        .map(str::trim)
        .filter(|c| !c.is_empty())
}

fn is_journal_meta_line(line: &str) -> bool {
    let trimmed = line.trim();
    trimmed.starts_with("-- cursor:") || trimmed == "-- No entries --"
}

fn journal_shows_unit_done(line: &str) -> bool {
    line.contains("Finished stack-backup.service")
        || line.contains("Failed to start stack-backup.service")
        || line.contains("stack-backup.service: Failed with result")
        || line.contains("stack-backup.service: Consumed")
}

fn format_catchup_journal_args(cursor: Option<&str>, start_epoch: u64) -> Vec<String> {
    let mut args = vec![
        "--user".to_string(),
        "-u".to_string(),
        "stack-backup.service".to_string(),
    ];
    if let Some(c) = cursor.filter(|s| !s.is_empty()) {
        args.push("--after-cursor".to_string());
        args.push(c.to_string());
    } else {
        args.push("--since".to_string());
        args.push(format!("@{start_epoch}"));
    }
    args.push("--show-cursor".to_string());
    args.push("--no-pager".to_string());
    args
}

fn filter_journal_lines(raw: &str) -> (Vec<String>, Option<String>, bool) {
    let mut out = Vec::new();
    let mut last_cursor = None;
    let mut saw_done = false;
    for line in raw.lines() {
        if let Some(cursor) = parse_journal_cursor_line(line) {
            last_cursor = Some(cursor.to_string());
            continue;
        }
        if is_journal_meta_line(line) {
            continue;
        }
        if journal_shows_unit_done(line) {
            saw_done = true;
        }
        out.push(line.to_string());
    }
    (out, last_cursor, saw_done)
}

fn capture_journal_cursor() -> Option<String> {
    let out = Command::new("journalctl")
        .args([
            "--user",
            "-u",
            "stack-backup.service",
            "-n",
            "1",
            "--show-cursor",
            "--no-pager",
        ])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let body = String::from_utf8_lossy(&out.stdout);
    let (_, cursor, _) = filter_journal_lines(&body);
    cursor
}

fn drain_missed_backup_journal(
    cursor: &Arc<Mutex<Option<String>>>,
    saw_done: &Arc<Mutex<bool>>,
    start_epoch: u64,
) {
    // Poll briefly so journald can flush trailing lines emitted right before unit exit.
    for attempt in 0..5 {
        let cur = cursor.lock().ok().and_then(|g| g.clone());
        let args = format_catchup_journal_args(cur.as_deref(), start_epoch);
        let Ok(out) = Command::new("journalctl").args(&args).output() else {
            return;
        };
        let mut printed_any = false;
        let mut done_now = saw_done.lock().ok().map(|g| *g).unwrap_or(false);
        if out.status.success() {
            let body = String::from_utf8_lossy(&out.stdout);
            let (lines, new_cursor, batch_done) = filter_journal_lines(&body);
            if let Some(nc) = new_cursor {
                if let Ok(mut guard) = cursor.lock() {
                    *guard = Some(nc);
                }
            }
            for line in lines {
                println!("{line}");
                printed_any = true;
            }
            if batch_done {
                done_now = true;
                if let Ok(mut guard) = saw_done.lock() {
                    *guard = true;
                }
            }
        }
        let _ = io::stdout().flush();
        if done_now && !printed_any {
            break;
        }
        if attempt < 4 {
            thread::sleep(Duration::from_millis(200));
        }
    }
}

fn cmd_backup(verbose: bool) -> ExitCode {
    let style = Style::stdout();
    let started = Instant::now();
    let start_epoch = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);

    let journal_cursor = Arc::new(Mutex::new(if verbose {
        capture_journal_cursor()
    } else {
        None
    }));
    let journal_done = Arc::new(Mutex::new(false));
    let mut journal_reader: Option<thread::JoinHandle<()>> = None;

    let mut journal_child = if verbose {
        let mut spawned = Command::new("journalctl")
            .args([
                "--user",
                "-u",
                "stack-backup.service",
                "-f",
                "-n",
                "0",
                "--show-cursor",
                "--no-pager",
            ])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok();
        if let Some(ref mut jc) = spawned {
            if let Some(stdout) = jc.stdout.take() {
                let cur = Arc::clone(&journal_cursor);
                let done = Arc::clone(&journal_done);
                journal_reader = Some(thread::spawn(move || {
                    let reader = BufReader::new(stdout);
                    for line in reader.lines().map_while(Result::ok) {
                        if let Some(c) = parse_journal_cursor_line(&line) {
                            if let Ok(mut guard) = cur.lock() {
                                *guard = Some(c.to_string());
                            }
                            continue;
                        }
                        if is_journal_meta_line(&line) {
                            continue;
                        }
                        if journal_shows_unit_done(&line) {
                            if let Ok(mut guard) = done.lock() {
                                *guard = true;
                            }
                        }
                        println!("{line}");
                        let _ = io::stdout().flush();
                    }
                }));
            }
        }
        spawned
    } else {
        None
    };

    let mut child = match Command::new("systemctl")
        .env("LC_ALL", "C")
        .args(["--user", "start", "stack-backup.service"])
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
    {
        Ok(c) => c,
        Err(e) => {
            if let Some(mut j) = journal_child.take() {
                let _ = j.kill();
                let _ = j.wait();
            }
            if let Some(h) = journal_reader.take() {
                let _ = h.join();
            }
            eprintln!("error: failed to run systemctl: {e}");
            return ExitCode::from(1);
        }
    };

    let stderr_reader = child.stderr.take().map(|mut pipe| {
        thread::spawn(move || {
            let mut buf = String::new();
            let _ = pipe.read_to_string(&mut buf);
            buf
        })
    });

    if verbose {
        println!("Starting stack-backup.service...");
    } else if style.is_fancy() {
        print!("{}", format_backup_progress(0));
        let _ = io::stdout().flush();
    } else {
        println!("Starting stack-backup.service...");
    }

    let status = loop {
        match child.try_wait() {
            Ok(Some(st)) => break st,
            Ok(None) => {
                if !verbose && style.is_fancy() {
                    let secs = started.elapsed().as_secs();
                    print!("\r\x1b[K{}", format_backup_progress(secs));
                    let _ = io::stdout().flush();
                }
                thread::sleep(Duration::from_millis(200));
            }
            Err(e) => {
                if let Some(mut j) = journal_child.take() {
                    let _ = j.kill();
                    let _ = j.wait();
                }
                if let Some(h) = journal_reader.take() {
                    let _ = h.join();
                }
                if !verbose && style.is_fancy() {
                    print!("\r\x1b[K");
                    let _ = io::stdout().flush();
                }
                eprintln!("error: failed waiting for systemctl: {e}");
                return ExitCode::from(1);
            }
        }
    };

    let elapsed = human_duration(started.elapsed().as_secs());
    let stderr = stderr_reader
        .and_then(|h| h.join().ok())
        .unwrap_or_default();

    if let Some(mut j) = journal_child.take() {
        thread::sleep(Duration::from_millis(150));
        let _ = j.kill();
        let _ = j.wait();
    }
    if let Some(h) = journal_reader.take() {
        let _ = h.join();
    }
    if verbose && !is_unit_not_found(&stderr) {
        drain_missed_backup_journal(&journal_cursor, &journal_done, start_epoch);
    }

    if status.success() {
        if !verbose && style.is_fancy() {
            print!("\r\x1b[K");
        }
        println!("{}", style.ok("", &format!("Backup complete ({elapsed})")));
        return ExitCode::SUCCESS;
    }

    if !verbose && style.is_fancy() {
        print!("\r\x1b[K");
        let _ = io::stdout().flush();
    }

    if is_unit_not_found(&stderr) {
        if let Some(home) = non_empty_env("HOME") {
            let fallback_script = PathBuf::from(home).join(".local/bin/stack-backup.sh");
            if fallback_script.is_file() {
                return run_backup_fallback_script(&fallback_script, verbose);
            }
        }
        eprintln!("{}", format_backup_failure(&stderr));
        return ExitCode::from(1);
    }

    eprintln!("{}", style.fail("", &format!("Backup failed ({elapsed})")));
    let trimmed = stderr.trim();
    if !trimmed.is_empty() {
        eprintln!("{trimmed}");
    }
    if !verbose {
        print_backup_journal_tail("25");
    }
    eprintln!("run: journalctl --user -u stack-backup.service -n 50 --no-pager");
    ExitCode::from(1)
}

fn parse_ps_ids(raw: &str) -> Vec<String> {
    raw.lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .collect()
}

fn parse_ps_names(raw: &str) -> Vec<String> {
    raw.lines()
        .map(|s| s.trim().trim_start_matches('/'))
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .collect()
}

fn partition_configured_targets(
    configured: &[String],
    existing: &[String],
) -> (Vec<String>, Vec<String>) {
    let mut present = Vec::new();
    let mut missing = Vec::new();
    for name in configured {
        if existing.iter().any(|e| e == name) {
            present.push(name.clone());
        } else {
            missing.push(name.clone());
        }
    }
    (present, missing)
}

fn format_status_lines(containers: &[PodmanContainer], missing: &[String]) -> Vec<String> {
    let width = containers
        .iter()
        .map(|c| c.name.trim_start_matches('/').len())
        .chain(missing.iter().map(String::len))
        .max()
        .unwrap_or(10)
        .max(10);
    let mut lines = Vec::with_capacity(containers.len() + missing.len());
    for c in containers {
        let name = c.name.trim_start_matches('/');
        let health = c
            .state
            .health
            .as_ref()
            .map(|h| h.status.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("none");
        let short_id: String = c.id.chars().take(12).collect();
        lines.push(format!(
            "{name:<width$} status={:<10} running={:<5} health={health:<8} image={} id={short_id}",
            c.state.status, c.state.running, c.image_name
        ));
    }
    for name in missing {
        lines.push(format!("{name:<width$} status=missing"));
    }
    lines
}

type StatusConfig = (Vec<String>, std::collections::BTreeMap<String, String>);

fn load_status_config(path: &std::path::Path) -> Result<StatusConfig, String> {
    let raw =
        fs::read_to_string(path).map_err(|e| format!("failed to read {}: {e}", path.display()))?;
    let ir =
        apply::parse_stack(&raw).map_err(|e| format!("failed to parse {}: {e}", path.display()))?;
    Ok((ir.container_names(), ir.container_to_service_map()))
}

#[cfg(test)]
fn load_container_names_from_config(path: &std::path::Path) -> Result<Vec<String>, String> {
    load_status_config(path).map(|(names, _)| names)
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

fn format_status_hint(
    containers: &[PodmanContainer],
    missing: &[String],
    unit_map: &std::collections::BTreeMap<String, String>,
    style: &Style,
) -> Option<String> {
    let failing = containers.iter().find_map(|c| {
        let name = c.name.trim_start_matches('/');
        let status_raw = if c.state.status.is_empty() {
            "unknown"
        } else {
            c.state.status.as_str()
        };
        let health_raw = c
            .state
            .health
            .as_ref()
            .map(|h| h.status.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("none");
        if status_raw != "running" || health_raw == "unhealthy" {
            Some(name)
        } else {
            None
        }
    });

    if let Some(first) = failing {
        let unit = unit_map.get(first).map(String::as_str).unwrap_or(first);
        return Some(format!(
            "{} inspect logs with journalctl --user -u {unit}.service -n 50 --no-pager",
            style.dim("Hint:")
        ));
    }

    if let Some(first) = missing.first().map(String::as_str) {
        let unit = unit_map.get(first).map(String::as_str).unwrap_or(first);
        return Some(format!(
            "{} start the service with systemctl --user start {unit}.service (if it fails, check journalctl --user -u {unit}.service -n 50 --no-pager)",
            style.dim("Hint:")
        ));
    }

    None
}

fn print_status_table(
    containers: &[PodmanContainer],
    missing: &[String],
    unit_map: &std::collections::BTreeMap<String, String>,
    style: &Style,
) {
    if !style.is_fancy() {
        for line in format_status_lines(containers, missing) {
            println!("{line}");
        }
        if let Some(hint) = format_status_hint(containers, missing, unit_map, style) {
            println!("\n{hint}");
        }
        return;
    }

    let svc_w = containers
        .iter()
        .map(|c| c.name.trim_start_matches('/').len())
        .chain(missing.iter().map(String::len))
        .max()
        .unwrap_or(0)
        .max("SERVICE".len());
    let status_w = containers
        .iter()
        .map(|c| c.state.status.len())
        .chain(missing.iter().map(|_| "missing".len()))
        .max()
        .unwrap_or(0)
        .max("STATUS".len());
    let health_w = containers
        .iter()
        .map(|c| {
            c.state
                .health
                .as_ref()
                .map(|h| h.status.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("none")
                .len()
        })
        .max()
        .unwrap_or(0)
        .max("HEALTH".len());
    let image_w = containers
        .iter()
        .map(|c| c.image_name.len())
        .max()
        .unwrap_or(0)
        .max("IMAGE".len());

    let header = format!(
        "{:<svc_w$}  {:<status_w$}  {:<health_w$}  {:<image_w$}  ID",
        "SERVICE", "STATUS", "HEALTH", "IMAGE"
    );
    println!("{}", style.dim(&header));

    for c in containers {
        let name = c.name.trim_start_matches('/');
        let status_raw = if c.state.status.is_empty() {
            "unknown"
        } else {
            c.state.status.as_str()
        };
        let health_raw = c
            .state
            .health
            .as_ref()
            .map(|h| h.status.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("none");
        let short_id: String = c.id.chars().take(12).collect();

        let status_padded = format!("{status_raw:<status_w$}");
        let status_styled = match status_raw {
            "running" => style.green(&status_padded),
            "created" | "paused" | "restarting" => style.yellow(&status_padded),
            _ => style.red(&status_padded),
        };
        let health_padded = format!("{health_raw:<health_w$}");
        let health_styled = match health_raw {
            "healthy" => style.green(&health_padded),
            "starting" => style.yellow(&health_padded),
            "none" => style.dim(&health_padded),
            _ => style.red(&health_padded),
        };

        println!(
            "{name:<svc_w$}  {status_styled}  {health_styled}  {:<image_w$}  {}",
            c.image_name,
            style.dim(&short_id)
        );
    }

    for name in missing {
        let status_styled = style.red(&format!("{:<status_w$}", "missing"));
        let health_styled = style.dim(&format!("{:<health_w$}", "-"));
        println!(
            "{name:<svc_w$}  {status_styled}  {health_styled}  {:<image_w$}  -",
            "-"
        );
    }

    if let Some(hint) = format_status_hint(containers, missing, unit_map, style) {
        println!("\n{hint}");
    }
}

fn cmd_status(config: Option<PathBuf>, fixture: Option<PathBuf>) -> ExitCode {
    let style = Style::stdout();
    let (configured_names, unit_map) = match &config {
        Some(path) => match load_status_config(path) {
            Ok((names, map)) => (Some(names), map),
            Err(e) => {
                eprintln!("error: {e}");
                return ExitCode::from(2);
            }
        },
        None => {
            let default_cfg = PathBuf::from("makeshack.toml");
            if fixture.is_none() && default_cfg.exists() {
                match load_status_config(&default_cfg) {
                    Ok((names, map)) => (Some(names), map),
                    Err(e) => {
                        eprintln!("error: {e}");
                        return ExitCode::from(2);
                    }
                }
            } else {
                (None, std::collections::BTreeMap::new())
            }
        }
    };

    let mut missing_names: Vec<String> = Vec::new();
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
                Some(names) => {
                    if names.is_empty() {
                        println!("No containers found");
                        return ExitCode::SUCCESS;
                    }
                    let existing = match Command::new("podman")
                        .args(["ps", "-a", "--format", "{{.Names}}"])
                        .output()
                    {
                        Ok(out) if out.status.success() => {
                            parse_ps_names(&String::from_utf8_lossy(&out.stdout))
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
                    };
                    let (present, missing) = partition_configured_targets(names, &existing);
                    missing_names = missing;
                    present
                }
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
                if missing_names.is_empty() {
                    println!("No containers found");
                } else {
                    print_status_table(&[], &missing_names, &unit_map, &style);
                }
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
        let present_names: Vec<String> = containers
            .iter()
            .map(|c| c.name.trim_start_matches('/').to_string())
            .collect();
        let (_, missing) = partition_configured_targets(names, &present_names);
        missing_names = missing;
        containers = filter_containers_by_name(containers, names);
    }

    if containers.is_empty() && missing_names.is_empty() {
        println!("No containers found");
        return ExitCode::SUCCESS;
    }

    print_status_table(&containers, &missing_names, &unit_map, &style);

    ExitCode::SUCCESS
}

fn main() -> ExitCode {
    let mut args = env::args().skip(1);
    match args.next().as_deref() {
        Some("-h" | "--help") => {
            println!("{USAGE}");
            ExitCode::SUCCESS
        }
        Some("-V" | "--version") => {
            println!("makeshack {VERSION}");
            ExitCode::SUCCESS
        }
        Some("check") => match parse_check_args(args) {
            Ok(CliAction::Help) => {
                println!("{USAGE_CHECK}");
                ExitCode::SUCCESS
            }
            Ok(CliAction::Run(())) => cmd_check(),
            Err(e) => {
                eprintln!("error: {e}\n{USAGE_CHECK}");
                ExitCode::from(2)
            }
        },
        Some("init") => {
            let parsed = match parse_init_args(args) {
                Ok(CliAction::Help) => {
                    println!("{USAGE_INIT}");
                    return ExitCode::SUCCESS;
                }
                Ok(CliAction::Run(p)) => p,
                Err(e) => {
                    eprintln!("error: {e}\n{USAGE_INIT}");
                    return ExitCode::from(2);
                }
            };
            let home = non_empty_env("HOME");
            match init::run_init(&parsed, home.as_deref()) {
                Ok(outcome) => {
                    init::print_outcome(parsed.template, &outcome, &Style::stdout());
                    ExitCode::SUCCESS
                }
                Err(init::InitError::Usage(e)) => {
                    eprintln!("error: {e}");
                    ExitCode::from(2)
                }
                Err(init::InitError::Runtime(e)) => {
                    eprintln!("error: {e}");
                    ExitCode::from(1)
                }
            }
        }
        Some("status") => match parse_status_args(args) {
            Ok(CliAction::Help) => {
                println!("{USAGE_STATUS}");
                ExitCode::SUCCESS
            }
            Ok(CliAction::Run(parsed)) => cmd_status(parsed.config, parsed.fixture),
            Err(e) => {
                eprintln!("error: {e}\n{USAGE_STATUS}");
                ExitCode::from(2)
            }
        },
        Some("apply") => {
            let parsed = match parse_apply_args(args) {
                Ok(CliAction::Help) => {
                    println!("{USAGE_APPLY}");
                    return ExitCode::SUCCESS;
                }
                Ok(CliAction::Run(p)) => p,
                Err(e) => {
                    eprintln!("error: {e}\n{USAGE_APPLY}");
                    return ExitCode::from(2);
                }
            };
            let home = non_empty_env("HOME");
            if parsed.systemd_dir.is_some() != parsed.stack_dir.is_some() {
                eprintln!(
                    "error: --systemd-dir and --stack-dir must be provided together (or omit both to use defaults under $HOME)"
                );
                return ExitCode::from(2);
            }
            if parsed.user_systemd_dir.is_some()
                && (parsed.systemd_dir.is_none() || parsed.stack_dir.is_none())
            {
                eprintln!(
                    "error: --user-systemd-dir must be provided together with --systemd-dir and --stack-dir (or omit all three to use defaults under $HOME)"
                );
                return ExitCode::from(2);
            }
            let both_explicit = parsed.systemd_dir.is_some() && parsed.stack_dir.is_some();
            let (ir, dirs) = if both_explicit {
                let ir = match apply::load_stack(&parsed.config) {
                    Ok(ir) => ir,
                    Err(e) => {
                        eprintln!("error: {e}");
                        return ExitCode::from(1);
                    }
                };
                let dirs = match resolve_apply_dirs(
                    parsed.systemd_dir,
                    parsed.stack_dir,
                    parsed.user_systemd_dir,
                    home.as_deref(),
                    ir.backup.is_some(),
                ) {
                    Ok(d) => d,
                    Err(e) => {
                        eprintln!("error: {e}");
                        return ExitCode::from(2);
                    }
                };
                (ir, dirs)
            } else {
                let dirs = match resolve_apply_dirs(
                    parsed.systemd_dir,
                    parsed.stack_dir,
                    parsed.user_systemd_dir,
                    home.as_deref(),
                    false,
                ) {
                    Ok(d) => d,
                    Err(e) => {
                        eprintln!("error: {e}");
                        return ExitCode::from(2);
                    }
                };
                let ir = match apply::load_stack(&parsed.config) {
                    Ok(ir) => ir,
                    Err(e) => {
                        eprintln!("error: {e}");
                        return ExitCode::from(1);
                    }
                };
                (ir, dirs)
            };
            let backup_runner = if both_explicit {
                None
            } else {
                home.as_deref()
                    .map(|h| PathBuf::from(h).join(".local/bin/stack-backup.sh"))
            };

            match apply::apply_stack(
                &ir,
                &dirs.systemd_dir,
                &dirs.stack_dir,
                dirs.user_systemd_dir.as_deref(),
                apply::ApplyOptions {
                    dry_run: parsed.dry_run,
                    force: parsed.force,
                    reload: parsed.reload,
                    backup_runner: backup_runner.as_deref(),
                },
            ) {
                Ok(()) => ExitCode::SUCCESS,
                Err(e) => {
                    eprintln!("error: {e}");
                    ExitCode::from(1)
                }
            }
        }
        Some("eject") => {
            let parsed = match parse_eject_args(args) {
                Ok(CliAction::Help) => {
                    println!("{USAGE_EJECT}");
                    return ExitCode::SUCCESS;
                }
                Ok(CliAction::Run(p)) => p,
                Err(e) => {
                    eprintln!("error: {e}\n{USAGE_EJECT}");
                    return ExitCode::from(2);
                }
            };
            let home = non_empty_env("HOME");
            let dirs = match resolve_eject_dirs(
                parsed.systemd_dir,
                parsed.stack_dir,
                parsed.user_systemd_dir,
                home.as_deref(),
            ) {
                Ok(d) => d,
                Err(e) => {
                    eprintln!("error: {e}");
                    return ExitCode::from(2);
                }
            };

            match eject::run_eject_dirs(&dirs, parsed.dry_run) {
                Ok(_) => ExitCode::SUCCESS,
                Err(e) => {
                    eprintln!("error: {e}");
                    ExitCode::from(1)
                }
            }
        }
        Some("backup") => match parse_backup_args(args) {
            Ok(CliAction::Help) => {
                println!("{USAGE_BACKUP}");
                ExitCode::SUCCESS
            }
            Ok(CliAction::Run(parsed)) => cmd_backup(parsed.verbose),
            Err(e) => {
                eprintln!("error: {e}\n{USAGE_BACKUP}");
                ExitCode::from(2)
            }
        },
        _ => {
            eprintln!("{USAGE}");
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
    fn loads_container_names_from_demo_generalized_and_static_configs() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));

        let demo_names = load_container_names_from_config(&root.join("makeshack.toml"))
            .expect("demo config should load");
        assert_eq!(demo_names, vec!["postgres", "rails", "caddy"]);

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
    fn formats_netns_error_with_targeted_pasta_hint_and_fallback() {
        let pasta_err = "Error: rootless netns: cleanup: 1 error occurred: * rootless netns: kill network process: permission denied\n";
        let formatted = format_netns_error(pasta_err);
        assert!(formatted.contains("kill network process: permission denied"));
        assert!(formatted.contains("/etc/apparmor.d/usr.bin.pasta"));
        assert!(formatted.contains("signal (receive) peer=podman,"));
        assert!(formatted.contains("sudo apparmor_parser -r /etc/apparmor.d/usr.bin.pasta"));
        assert!(formatted.contains("docs/quirks.md"));

        let generic_err = "Error: cannot clone: Operation not permitted\n";
        let fallback = format_netns_error(generic_err);
        assert_eq!(
            fallback,
            "Error: cannot clone: Operation not permitted (check AppArmor userns profile or kernel support)"
        );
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

        let missing = format_backup_timer_status(Some("not-found"), Some("inactive"));
        assert!(missing.starts_with("WARN stack-backup.timer: not installed"));
    }

    #[test]
    fn formats_last_backup_status() {
        let show = |active: &str, result: &str, exit: &str| {
            format_last_backup_status(&format!(
                "Result={result}\nExecMainExitTimestamp={exit}\nLoadState=loaded\nActiveState={active}\n"
            ))
            .unwrap()
        };
        let at = "Thu 2026-12-31 03:41:07 UTC";

        let failed = show("failed", "exit-code", at);
        assert!(
            failed.starts_with(&format!(
                "WARN stack-backup.service: the last backup failed on {at} (exit-code;"
            )),
            "got: {failed}"
        );
        assert!(failed.contains("journalctl --user -u stack-backup.service"));
        // The runner could not be started at all
        assert!(show("failed", "resources", "").contains("the last backup failed (resources;"));

        assert_eq!(
            show("inactive", "success", at),
            format!("OK   stack-backup.service: the last backup succeeded on {at}")
        );
        assert!(
            show("inactive", "success", "").starts_with("OK   stack-backup.service: no result yet")
        );
        assert!(show("activating", "success", "").contains("running now"));

        let not_found = "LoadState=not-found\nActiveState=inactive\nResult=success\n";
        assert_eq!(format_last_backup_status(not_found), None);
        assert_eq!(format_last_backup_status(""), None);
    }

    #[test]
    fn detects_missing_unit_and_formats_backup_failure() {
        assert!(is_unit_not_found(
            "Failed to start stack-backup.service: Unit stack-backup.service not found."
        ));
        assert!(is_unit_not_found(
            "Unit stack-backup.service does not exist."
        ));
        assert!(is_unit_not_found(
            "Failed to start stack-backup.service: Unit stack-backup.service not loaded."
        ));
        assert!(!is_unit_not_found(
            "Failed to start stack-backup.service: rclone: command not found"
        ));
        assert!(!is_unit_not_found(
            "Job for stack-backup.service failed because the control process exited with error code."
        ));

        let msg = format_backup_failure("Job failed");
        assert!(msg.contains("Job failed"));
        assert!(msg.contains("journalctl --user -u stack-backup.service -n 50 --no-pager"));

        let empty_msg = format_backup_failure("   ");
        assert!(empty_msg.contains("journalctl --user -u stack-backup.service -n 50 --no-pager"));
    }

    #[test]
    fn parses_init_args_and_rejects_invalid_inputs() {
        let to_args = |items: &[&str]| items.iter().map(|s| s.to_string()).collect::<Vec<_>>();

        assert_eq!(
            parse_init_args(to_args(&[]).into_iter()).unwrap(),
            CliAction::Run(init::InitArgs::default())
        );
        for (raw, expected) in [
            ("static-site", init::Template::StaticSite),
            ("app", init::Template::App),
            ("app-db", init::Template::AppDb),
            ("multi-app", init::Template::MultiApp),
        ] {
            let CliAction::Run(parsed) =
                parse_init_args(to_args(&["--template", raw]).into_iter()).unwrap()
            else {
                panic!("expected CliAction::Run");
            };
            assert_eq!(parsed.template, expected);
        }

        let CliAction::Run(parsed) = parse_init_args(
            to_args(&[
                "--template",
                "app-db",
                "--dir",
                "/tmp/node",
                "--site-dir",
                "/tmp/site",
                "--force",
            ])
            .into_iter(),
        )
        .unwrap() else {
            panic!("expected CliAction::Run");
        };
        assert_eq!(parsed.template, init::Template::AppDb);
        assert_eq!(parsed.dir, Some(PathBuf::from("/tmp/node")));
        assert_eq!(parsed.site_dir, Some(PathBuf::from("/tmp/site")));
        assert!(parsed.force);

        for flag in ["--template", "--dir", "--site-dir"] {
            let err = parse_init_args(to_args(&[flag]).into_iter()).unwrap_err();
            assert!(err.contains(flag), "expected {flag} in error: {err}");
        }
        let err_tpl = parse_init_args(to_args(&["--template", "nope"]).into_iter()).unwrap_err();
        for name in ["static-site", "app", "app-db", "multi-app"] {
            assert!(
                err_tpl.contains(name),
                "expected {name} in error: {err_tpl}"
            );
        }
        assert!(parse_init_args(to_args(&["my-dir"]).into_iter()).is_err());
        assert!(parse_init_args(to_args(&["--bogus"]).into_iter()).is_err());
    }

    #[test]
    fn rejects_missing_flag_values_across_subcommands() {
        let to_args = |items: &[&str]| items.iter().map(|s| s.to_string()).collect::<Vec<_>>();

        for flag in ["--config", "--fixture"] {
            let err = parse_status_args(to_args(&[flag]).into_iter()).unwrap_err();
            assert!(err.contains(flag), "expected {flag} in error: {err}");
        }
        for flag in [
            "--config",
            "--systemd-dir",
            "--stack-dir",
            "--user-systemd-dir",
        ] {
            let err = parse_apply_args(to_args(&[flag]).into_iter()).unwrap_err();
            assert!(err.contains(flag), "expected {flag} in error: {err}");
        }
        for flag in ["--systemd-dir", "--stack-dir", "--user-systemd-dir"] {
            let err = parse_eject_args(to_args(&[flag]).into_iter()).unwrap_err();
            assert!(err.contains(flag), "expected {flag} in error: {err}");
        }

        let err_empty = parse_apply_args(to_args(&["--systemd-dir", ""]).into_iter()).unwrap_err();
        assert!(err_empty.contains("--systemd-dir"));

        let CliAction::Run(parsed) = parse_apply_args(
            to_args(&["--systemd-dir", "/tmp/units", "--stack-dir", "/tmp/stack"]).into_iter(),
        )
        .expect("explicit dirs should parse") else {
            panic!("expected CliAction::Run");
        };
        assert_eq!(parsed.systemd_dir, Some(PathBuf::from("/tmp/units")));
        assert_eq!(parsed.stack_dir, Some(PathBuf::from("/tmp/stack")));
        assert_eq!(parsed.user_systemd_dir, None);
        assert!(!parsed.reload, "--systemd-dir must disable reload");

        let CliAction::Run(user_only) =
            parse_apply_args(to_args(&["--user-systemd-dir", "/tmp/user-units"]).into_iter())
                .expect("explicit user-systemd-dir should parse")
        else {
            panic!("expected CliAction::Run");
        };
        assert_eq!(
            user_only.user_systemd_dir,
            Some(PathBuf::from("/tmp/user-units"))
        );
        assert!(!user_only.reload, "--user-systemd-dir must disable reload");
    }

    #[test]
    fn resolves_default_dirs_lazily_and_rejects_unset_home() {
        assert_eq!(
            resolve_dir(Some(PathBuf::from("/custom")), None, ".config/stack").unwrap(),
            PathBuf::from("/custom")
        );
        assert_eq!(
            resolve_dir(None, Some("/home/alice"), ".config/stack").unwrap(),
            PathBuf::from("/home/alice/.config/stack")
        );
        assert!(resolve_dir(None, None, ".config/stack").is_err());
        assert!(resolve_dir(None, Some(""), ".config/stack").is_err());

        assert_eq!(
            resolve_apply_dirs(
                Some(PathBuf::from("/sd")),
                Some(PathBuf::from("/st")),
                None,
                None,
                false,
            )
            .unwrap(),
            ApplyDirs {
                systemd_dir: PathBuf::from("/sd"),
                stack_dir: PathBuf::from("/st"),
                user_systemd_dir: None,
            }
        );
        assert!(resolve_apply_dirs(
            Some(PathBuf::from("/sd")),
            Some(PathBuf::from("/st")),
            None,
            Some("/home/alice"),
            true,
        )
        .is_err());
        assert_eq!(
            resolve_apply_dirs(
                Some(PathBuf::from("/sd")),
                Some(PathBuf::from("/st")),
                Some(PathBuf::from("/usd")),
                None,
                true,
            )
            .unwrap(),
            ApplyDirs {
                systemd_dir: PathBuf::from("/sd"),
                stack_dir: PathBuf::from("/st"),
                user_systemd_dir: Some(PathBuf::from("/usd")),
            }
        );
        assert_eq!(
            resolve_apply_dirs(None, None, None, Some("/home/alice"), true).unwrap(),
            ApplyDirs {
                systemd_dir: PathBuf::from("/home/alice/.config/containers/systemd"),
                stack_dir: PathBuf::from("/home/alice/.config/stack"),
                user_systemd_dir: Some(PathBuf::from("/home/alice/.config/systemd/user")),
            }
        );
        assert!(resolve_apply_dirs(
            Some(PathBuf::from("/sd")),
            None,
            None,
            Some("/home/alice"),
            false
        )
        .is_err());
        assert!(resolve_apply_dirs(
            None,
            Some(PathBuf::from("/st")),
            None,
            Some("/home/alice"),
            false
        )
        .is_err());
        assert!(resolve_apply_dirs(
            None,
            None,
            Some(PathBuf::from("/usd")),
            Some("/home/alice"),
            false
        )
        .is_err());
        assert!(resolve_apply_dirs(
            Some(PathBuf::from("/sd")),
            None,
            Some(PathBuf::from("/usd")),
            Some("/home/alice"),
            false
        )
        .is_err());
        assert!(resolve_apply_dirs(
            None,
            Some(PathBuf::from("/st")),
            Some(PathBuf::from("/usd")),
            Some("/home/alice"),
            false
        )
        .is_err());
        assert!(resolve_apply_dirs(None, None, None, None, false).is_err());

        assert_eq!(
            resolve_eject_dirs(Some(PathBuf::from("/sd")), None, None, None).unwrap(),
            vec![PathBuf::from("/sd")]
        );
        assert_eq!(
            resolve_eject_dirs(None, Some(PathBuf::from("/st")), None, None).unwrap(),
            vec![PathBuf::from("/st")]
        );
        assert_eq!(
            resolve_eject_dirs(None, None, Some(PathBuf::from("/usd")), None).unwrap(),
            vec![PathBuf::from("/usd")]
        );
        assert_eq!(
            resolve_eject_dirs(
                Some(PathBuf::from("/sd")),
                Some(PathBuf::from("/st")),
                Some(PathBuf::from("/usd")),
                None,
            )
            .unwrap(),
            vec![
                PathBuf::from("/sd"),
                PathBuf::from("/st"),
                PathBuf::from("/usd"),
            ]
        );
        assert_eq!(
            resolve_eject_dirs(None, None, None, Some("/home/alice")).unwrap(),
            vec![
                PathBuf::from("/home/alice/.config/containers/systemd"),
                PathBuf::from("/home/alice/.config/stack"),
                PathBuf::from("/home/alice/.config/systemd/user"),
            ]
        );
        assert!(resolve_eject_dirs(None, None, None, None).is_err());
    }

    #[test]
    fn partitions_and_formats_partial_status() {
        let existing = parse_ps_names("/postgres\ncaddy\n\n");
        assert_eq!(existing, vec!["postgres", "caddy"]);

        let configured = vec![
            "postgres".to_string(),
            "rails".to_string(),
            "caddy".to_string(),
        ];
        let (present, missing) = partition_configured_targets(&configured, &existing);
        assert_eq!(present, vec!["postgres", "caddy"]);
        assert_eq!(missing, vec!["rails"]);

        let containers = vec![PodmanContainer {
            id: "6c06441a23c985b2".to_string(),
            name: "/postgres".to_string(),
            image_name: "docker.io/library/postgres:17-alpine".to_string(),
            state: PodmanState {
                status: "running".to_string(),
                running: true,
                health: Some(PodmanHealth {
                    status: "healthy".to_string(),
                }),
            },
        }];
        let lines = format_status_lines(&containers, &missing);
        assert_eq!(lines.len(), 2);
        assert!(lines[0].starts_with("postgres"));
        assert!(lines[0].contains("status=running"));
        assert!(lines[0].contains("health=healthy"));
        assert_eq!(lines[1], "rails      status=missing");

        let long_missing = vec!["very-long-worker".to_string()];
        let aligned = format_status_lines(&containers, &long_missing);
        assert_eq!(
            aligned[0].find("status="),
            aligned[1].find("status="),
            "status columns should align for names longer than 10 chars"
        );
    }

    #[test]
    fn parses_backup_args_and_formats_progress() {
        let to_args = |items: &[&str]| items.iter().map(|s| s.to_string()).collect::<Vec<_>>();

        assert_eq!(
            parse_backup_args(to_args(&[]).into_iter()).unwrap(),
            CliAction::Run(BackupArgs { verbose: false })
        );
        assert_eq!(
            parse_backup_args(to_args(&["--verbose"]).into_iter()).unwrap(),
            CliAction::Run(BackupArgs { verbose: true })
        );
        assert_eq!(
            parse_backup_args(to_args(&["-v"]).into_iter()).unwrap(),
            CliAction::Run(BackupArgs { verbose: true })
        );
        let err = parse_backup_args(to_args(&["--bogus"]).into_iter()).unwrap_err();
        assert!(err.contains("--bogus"));

        assert_eq!(
            format_backup_progress(4),
            "Running stack-backup.service... 4s"
        );
        assert_eq!(
            format_backup_progress(72),
            "Running stack-backup.service... 1m 12s"
        );
    }

    #[test]
    fn status_hint_resolves_custom_container_name_and_emits_plain() {
        let mut unit_map = std::collections::BTreeMap::new();
        unit_map.insert("my-backend".to_string(), "api".to_string());

        let containers = vec![PodmanContainer {
            id: "deadbeef1234".to_string(),
            name: "/my-backend".to_string(),
            image_name: "docker.io/library/alpine:latest".to_string(),
            state: PodmanState {
                status: "exited".to_string(),
                running: false,
                health: None,
            },
        }];

        let plain = Style::plain();
        let hint = format_status_hint(&containers, &[], &unit_map, &plain)
            .expect("unhealthy/exited container should produce hint");
        assert_eq!(
            hint,
            "Hint: inspect logs with journalctl --user -u api.service -n 50 --no-pager"
        );

        let fallback_hint =
            format_status_hint(&containers, &[], &std::collections::BTreeMap::new(), &plain)
                .expect("fallback hint should be produced");
        assert_eq!(
            fallback_hint,
            "Hint: inspect logs with journalctl --user -u my-backend.service -n 50 --no-pager"
        );

        let missing_hint = format_status_hint(&[], &["my-backend".to_string()], &unit_map, &plain)
            .expect("missing container should produce hint");
        assert_eq!(
            missing_hint,
            "Hint: start the service with systemctl --user start api.service (if it fails, check journalctl --user -u api.service -n 50 --no-pager)"
        );

        let unhealthy = vec![PodmanContainer {
            id: "cafebabe5678".to_string(),
            name: "/my-backend".to_string(),
            image_name: "docker.io/library/alpine:latest".to_string(),
            state: PodmanState {
                status: "running".to_string(),
                running: true,
                health: Some(PodmanHealth {
                    status: "unhealthy".to_string(),
                }),
            },
        }];
        let unhealthy_hint = format_status_hint(&unhealthy, &[], &unit_map, &plain)
            .expect("unhealthy container should produce hint");
        assert_eq!(
            unhealthy_hint,
            "Hint: inspect logs with journalctl --user -u api.service -n 50 --no-pager"
        );

        let healthy = vec![PodmanContainer {
            id: "0123456789ab".to_string(),
            name: "/my-backend".to_string(),
            image_name: "docker.io/library/alpine:latest".to_string(),
            state: PodmanState {
                status: "running".to_string(),
                running: true,
                health: Some(PodmanHealth {
                    status: "healthy".to_string(),
                }),
            },
        }];
        assert_eq!(format_status_hint(&healthy, &[], &unit_map, &plain), None);
    }

    #[test]
    fn parsers_support_help_and_equals_syntax_and_distinguish_positionals() {
        let to_args = |items: &[&str]| items.iter().map(|s| s.to_string()).collect::<Vec<_>>();

        for flag in ["-h", "--help"] {
            assert_eq!(
                parse_check_args(to_args(&[flag]).into_iter()).unwrap(),
                CliAction::Help
            );
            assert_eq!(
                parse_init_args(to_args(&[flag]).into_iter()).unwrap(),
                CliAction::Help
            );
            assert_eq!(
                parse_status_args(to_args(&[flag]).into_iter()).unwrap(),
                CliAction::Help
            );
            assert_eq!(
                parse_apply_args(to_args(&[flag]).into_iter()).unwrap(),
                CliAction::Help
            );
            assert_eq!(
                parse_eject_args(to_args(&[flag]).into_iter()).unwrap(),
                CliAction::Help
            );
            assert_eq!(
                parse_backup_args(to_args(&[flag]).into_iter()).unwrap(),
                CliAction::Help
            );
        }

        // --flag=value across init, status, apply, eject
        let CliAction::Run(init_p) = parse_init_args(
            to_args(&[
                "--template=app-db",
                "--dir=/tmp/a=b",
                "--site-dir=/tmp/site",
            ])
            .into_iter(),
        )
        .unwrap() else {
            panic!("expected Run");
        };
        assert_eq!(init_p.template, init::Template::AppDb);
        assert_eq!(init_p.dir, Some(PathBuf::from("/tmp/a=b")));
        assert_eq!(init_p.site_dir, Some(PathBuf::from("/tmp/site")));

        let CliAction::Run(status_p) = parse_status_args(
            to_args(&["--config=path/to/makeshack.toml", "--fixture=fix.json"]).into_iter(),
        )
        .unwrap() else {
            panic!("expected Run");
        };
        assert_eq!(
            status_p.config,
            Some(PathBuf::from("path/to/makeshack.toml"))
        );
        assert_eq!(status_p.fixture, Some(PathBuf::from("fix.json")));

        let CliAction::Run(apply_p) = parse_apply_args(
            to_args(&[
                "--config=alt.toml",
                "--systemd-dir=/tmp/sd",
                "--stack-dir=/tmp/st",
            ])
            .into_iter(),
        )
        .unwrap() else {
            panic!("expected Run");
        };
        assert_eq!(apply_p.config, PathBuf::from("alt.toml"));
        assert_eq!(apply_p.systemd_dir, Some(PathBuf::from("/tmp/sd")));
        assert_eq!(apply_p.stack_dir, Some(PathBuf::from("/tmp/st")));
        assert!(!apply_p.reload);

        let CliAction::Run(eject_p) = parse_eject_args(
            to_args(&["--systemd-dir=/tmp/sd", "--stack-dir=/tmp/st"]).into_iter(),
        )
        .unwrap() else {
            panic!("expected Run");
        };
        assert_eq!(eject_p.systemd_dir, Some(PathBuf::from("/tmp/sd")));
        assert_eq!(eject_p.stack_dir, Some(PathBuf::from("/tmp/st")));

        // Empty --flag= rejected
        assert!(parse_status_args(to_args(&["--config="]).into_iter())
            .unwrap_err()
            .contains("missing value for --config"));
        assert!(parse_apply_args(to_args(&["--systemd-dir="]).into_iter())
            .unwrap_err()
            .contains("missing value for --systemd-dir"));

        // Boolean flags reject =value
        assert!(parse_apply_args(to_args(&["--dry-run=yes"]).into_iter())
            .unwrap_err()
            .contains("unknown apply flag: --dry-run=yes"));
        assert!(parse_backup_args(to_args(&["--verbose=1"]).into_iter())
            .unwrap_err()
            .contains("unknown backup flag: --verbose=1"));

        // Positional args distinguished from unknown flags
        for (err, expected) in [
            (
                parse_check_args(to_args(&["foo"]).into_iter()).unwrap_err(),
                "unexpected positional argument 'foo'",
            ),
            (
                parse_init_args(to_args(&["foo"]).into_iter()).unwrap_err(),
                "unexpected positional argument 'foo'",
            ),
            (
                parse_status_args(to_args(&["foo"]).into_iter()).unwrap_err(),
                "unexpected positional argument 'foo'",
            ),
            (
                parse_apply_args(to_args(&["foo"]).into_iter()).unwrap_err(),
                "unexpected positional argument 'foo'",
            ),
            (
                parse_eject_args(to_args(&["foo"]).into_iter()).unwrap_err(),
                "unexpected positional argument 'foo'",
            ),
            (
                parse_backup_args(to_args(&["foo"]).into_iter()).unwrap_err(),
                "unexpected positional argument 'foo'",
            ),
        ] {
            assert!(err.contains(expected), "expected '{expected}' in '{err}'");
        }
        assert!(parse_status_args(to_args(&["--nope"]).into_iter())
            .unwrap_err()
            .contains("unknown status flag: --nope"));
    }

    #[test]
    fn journal_cursor_filtering_and_catchup_args() {
        assert_eq!(
            parse_journal_cursor_line("-- cursor: s=abc123;i=42"),
            Some("s=abc123;i=42")
        );
        assert_eq!(parse_journal_cursor_line("normal log line"), None);

        let raw = "-- No entries --\n\
                   Dec 28 00:31:03 host stack-backup.sh[1]: [4/4] Encrypting & uploading...\n\
                   -- cursor: s=abc;i=1\n\
                   Dec 28 00:31:04 host systemd[1]: Finished stack-backup.service - Makeshack.\n\
                   -- cursor: s=abc;i=2\n";
        let (lines, cursor, saw_done) = filter_journal_lines(raw);
        assert_eq!(lines.len(), 2);
        assert!(lines[0].contains("[4/4]"));
        assert!(lines[1].contains("Finished stack-backup.service"));
        assert_eq!(cursor.as_deref(), Some("s=abc;i=2"));
        assert!(saw_done);

        let with_cursor = format_catchup_journal_args(Some("s=abc;i=2"), 1700000000);
        assert_eq!(
            with_cursor,
            vec![
                "--user",
                "-u",
                "stack-backup.service",
                "--after-cursor",
                "s=abc;i=2",
                "--show-cursor",
                "--no-pager"
            ]
        );
        let without_cursor = format_catchup_journal_args(None, 1700000000);
        assert_eq!(
            without_cursor,
            vec![
                "--user",
                "-u",
                "stack-backup.service",
                "--since",
                "@1700000000",
                "--show-cursor",
                "--no-pager"
            ]
        );
    }

    #[test]
    fn backup_failure_missing_unit_does_not_suggest_journalctl() {
        let msg = format_backup_failure(
            "Failed to start stack-backup.service: Unit stack-backup.service not found.",
        );
        assert!(
            !msg.contains("journalctl"),
            "unexpected journalctl hint: {msg}"
        );
        assert!(
            msg.contains("stack-backup.sh"),
            "expected fallback script hint: {msg}"
        );
        assert!(msg.contains("not installed"), "expected setup hint: {msg}");

        let not_loaded = format_backup_failure(
            "Failed to start stack-backup.service: Unit stack-backup.service not loaded.",
        );
        assert!(
            !not_loaded.contains("journalctl"),
            "unexpected journalctl hint: {not_loaded}"
        );
    }
}
