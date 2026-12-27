use crate::apply::{has_managed_header, is_temp_file_name, write_atomic, MANAGED_HEADER};
use crate::ui::Style;
use std::fs;
use std::path::{Path, PathBuf};

pub fn eject_dir(dir: &Path, dry_run: bool) -> Result<usize, String> {
    if !dir.exists() {
        return Ok(0);
    }

    let mut entries = Vec::new();
    let read_dir =
        fs::read_dir(dir).map_err(|e| format!("failed to read {}: {e}", dir.display()))?;
    for res in read_dir {
        let entry = res.map_err(|e| format!("failed to read entry in {}: {e}", dir.display()))?;
        let file_type = entry
            .file_type()
            .map_err(|e| format!("failed to inspect {}: {e}", entry.path().display()))?;
        if file_type.is_file() {
            entries.push(entry.path());
        }
    }
    entries.sort();

    let header = MANAGED_HEADER.as_bytes();
    let style = Style::stdout();
    let mut ejected = 0;

    for path in entries {
        if path
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(is_temp_file_name)
        {
            continue;
        }
        if !has_managed_header(&path)? {
            continue;
        }
        let bytes =
            fs::read(&path).map_err(|e| format!("failed to read {}: {e}", path.display()))?;
        if let Some(stripped) = bytes.strip_prefix(header) {
            if dry_run {
                let label = if style.is_fancy() {
                    style.bold(&style.cyan("WOULD EJECT"))
                } else {
                    "WOULD EJECT".to_string()
                };
                println!("{label} {}", path.display());
            } else {
                write_atomic(&path, stripped)?;
                println!("{} {}", style.green("EJECTED"), path.display());
            }
            ejected += 1;
        }
    }

    Ok(ejected)
}

pub fn run_eject_dirs(dirs: &[PathBuf], dry_run: bool) -> Result<usize, String> {
    let style = Style::stdout();
    let mut total = 0;
    for dir in dirs {
        total += eject_dir(dir, dry_run)?;
    }
    if total == 0 {
        println!("{}", style.dim("NOTHING TO EJECT (no managed files found)"));
    } else {
        let noun = if total == 1 { "file" } else { "files" };
        if dry_run {
            println!("Dry run complete: {total} {noun} would be ejected.");
        } else {
            println!("Ejected {total} {noun} (zero container restarts).");
            println!(
                "{}",
                style.dim("Note: run 'systemctl --user daemon-reload' later when you want systemd to pick up the updated unit files.")
            );
        }
    }
    Ok(total)
}

#[cfg(test)]
pub fn run_eject(systemd_dir: &Path, stack_dir: &Path, dry_run: bool) -> Result<usize, String> {
    run_eject_dirs(
        &[systemd_dir.to_path_buf(), stack_dir.to_path_buf()],
        dry_run,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::apply::{run_apply, MANAGED_HEADER};
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(label: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("makeshack-{label}-{nanos}"));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn apply_then_eject_roundtrips_cleanly() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let tmp = temp_dir("eject-test");
        let systemd_dir = tmp.join("systemd");
        let stack_dir = tmp.join("stack");
        fs::create_dir_all(&stack_dir).unwrap();

        // Plant an unmanaged file that eject must not touch
        let secret_file = stack_dir.join("postgres.env");
        fs::write(&secret_file, "POSTGRES_PASSWORD=keepme\n").unwrap();

        // Apply to temp dirs (reload=false)
        run_apply(
            &root.join("makeshack.toml"),
            &systemd_dir,
            &stack_dir,
            None,
            false,
            false,
            false,
        )
        .expect("apply should succeed");

        // Eject should strip headers from all 8 managed files
        let count = run_eject(&systemd_dir, &stack_dir, false).expect("eject should succeed");
        assert_eq!(count, 8);

        // Unmanaged file is untouched
        assert_eq!(
            fs::read_to_string(&secret_file).unwrap(),
            "POSTGRES_PASSWORD=keepme\n"
        );

        // Ejected Caddyfile matches demo fixture verbatim with no managed header
        let caddy = fs::read_to_string(stack_dir.join("Caddyfile")).unwrap();
        assert!(!caddy.starts_with(MANAGED_HEADER));
        let fixture = fs::read_to_string(root.join("tests/fixtures/demo/stack/Caddyfile")).unwrap();
        assert_eq!(caddy, fixture);

        // Second eject is a clean no-op
        let count2 =
            run_eject(&systemd_dir, &stack_dir, false).expect("second eject should succeed");
        assert_eq!(count2, 0);

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn apply_then_eject_roundtrips_generalized_and_static_site() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let cases = [
            (
                "generalized",
                "tests/fixtures/generalized/makeshack.toml",
                "tests/fixtures/generalized",
                7usize,
                "db.env",
            ),
            (
                "static-site",
                "tests/fixtures/static_site/makeshack.toml",
                "tests/fixtures/static_site",
                4usize,
                "site.env",
            ),
        ];

        for (label, config_rel, fixture_rel, expected_count, env_name) in cases {
            let tmp = temp_dir(label);
            let systemd_dir = tmp.join("systemd");
            let stack_dir = tmp.join("stack");
            fs::create_dir_all(&stack_dir).unwrap();

            let env_file = stack_dir.join(env_name);
            fs::write(&env_file, "SECRET_TOKEN=keepme\n").unwrap();

            run_apply(
                &root.join(config_rel),
                &systemd_dir,
                &stack_dir,
                None,
                false,
                false,
                false,
            )
            .unwrap_or_else(|e| panic!("apply failed for {label}: {e}"));

            let count = run_eject(&systemd_dir, &stack_dir, false)
                .unwrap_or_else(|e| panic!("eject failed for {label}: {e}"));
            assert_eq!(count, expected_count, "unexpected eject count for {label}");

            assert_eq!(
                fs::read_to_string(&env_file).unwrap(),
                "SECRET_TOKEN=keepme\n",
                "{env_name} must remain untouched for {label}"
            );

            let caddy = fs::read_to_string(stack_dir.join("Caddyfile")).unwrap();
            assert!(!caddy.starts_with(MANAGED_HEADER));
            let expected_caddy =
                fs::read_to_string(root.join(fixture_rel).join("stack/Caddyfile")).unwrap();
            assert_eq!(caddy, expected_caddy, "Caddyfile mismatch for {label}");

            let count2 = run_eject(&systemd_dir, &stack_dir, false).unwrap();
            assert_eq!(count2, 0, "second eject should be a no-op for {label}");

            let _ = fs::remove_dir_all(&tmp);
        }
    }

    #[test]
    fn dry_run_eject_leaves_managed_headers_intact() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let tmp = temp_dir("eject-dry-run");
        let systemd_dir = tmp.join("systemd");
        let stack_dir = tmp.join("stack");

        run_apply(
            &root.join("makeshack.toml"),
            &systemd_dir,
            &stack_dir,
            None,
            false,
            false,
            false,
        )
        .unwrap();

        let count = run_eject(&systemd_dir, &stack_dir, true).unwrap();
        assert_eq!(count, 8);
        let caddy = fs::read_to_string(stack_dir.join("Caddyfile")).unwrap();
        assert!(caddy.starts_with(MANAGED_HEADER));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[test]
    fn eject_skips_symlinks() {
        use std::os::unix::fs::symlink;

        let tmp = temp_dir("eject-symlink");
        let systemd_dir = tmp.join("systemd");
        let stack_dir = tmp.join("stack");
        fs::create_dir_all(&systemd_dir).unwrap();
        fs::create_dir_all(&stack_dir).unwrap();

        let external = tmp.join("external.container");
        let original = format!("{MANAGED_HEADER}[Container]\nImage=alpine\n");
        fs::write(&external, &original).unwrap();
        symlink(&external, systemd_dir.join("linked.container")).unwrap();

        let count = run_eject(&systemd_dir, &stack_dir, false).unwrap();
        assert_eq!(count, 0);
        assert_eq!(fs::read_to_string(&external).unwrap(), original);

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn eject_skips_temp_files() {
        let tmp = temp_dir("eject-temp");
        let systemd_dir = tmp.join("systemd");
        let stack_dir = tmp.join("stack");
        fs::create_dir_all(&systemd_dir).unwrap();
        fs::create_dir_all(&stack_dir).unwrap();

        let leftover = systemd_dir.join(".rails.container.makeshack-tmp.123.0");
        let original = format!("{MANAGED_HEADER}[Container]\nImage=alpine\n");
        fs::write(&leftover, &original).unwrap();

        let count = run_eject(&systemd_dir, &stack_dir, false).unwrap();
        assert_eq!(count, 0);
        assert_eq!(fs::read_to_string(&leftover).unwrap(), original);

        let _ = fs::remove_dir_all(&tmp);
    }
}
