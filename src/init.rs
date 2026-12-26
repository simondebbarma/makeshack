use crate::apply::write_atomic;
use crate::ui::Style;
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

const STATIC_SITE_TEMPLATE: &str = include_str!("../examples/makeshack.static-site.toml");
const APP_TEMPLATE: &str = include_str!("templates/app.toml");
const APP_DB_TEMPLATE: &str = include_str!("../examples/makeshack.generalized.toml");
const MULTI_APP_TEMPLATE: &str = include_str!("../examples/makeshack.multi-app.toml");
const WELCOME_HTML: &str = include_str!("templates/welcome.html");

pub const VALID_TEMPLATES: &str = "static-site, app, app-db, multi-app";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Template {
    #[default]
    StaticSite,
    App,
    AppDb,
    MultiApp,
}

impl Template {
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw {
            "static-site" => Ok(Self::StaticSite),
            "app" => Ok(Self::App),
            "app-db" => Ok(Self::AppDb),
            "multi-app" => Ok(Self::MultiApp),
            other => Err(format!(
                "unknown template '{other}' (expected one of: {VALID_TEMPLATES})"
            )),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::StaticSite => "static-site",
            Self::App => "app",
            Self::AppDb => "app-db",
            Self::MultiApp => "multi-app",
        }
    }

    pub fn manifest(self) -> &'static str {
        match self {
            Self::StaticSite => STATIC_SITE_TEMPLATE,
            Self::App => APP_TEMPLATE,
            Self::AppDb => APP_DB_TEMPLATE,
            Self::MultiApp => MULTI_APP_TEMPLATE,
        }
    }
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct InitArgs {
    pub template: Template,
    pub dir: Option<PathBuf>,
    pub site_dir: Option<PathBuf>,
    pub force: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub struct InitOutcome {
    pub written: Vec<PathBuf>,
    pub notes: Vec<String>,
    pub warnings: Vec<String>,
    pub manifest_path: Option<PathBuf>,
    pub skipped_index_html: bool,
}

enum Conflict {
    Directory(PathBuf),
    File(PathBuf),
    Symlink(PathBuf),
}

struct PlannedWrite {
    path: PathBuf,
    content: &'static [u8],
}

struct SiteDirPlan {
    target: Option<PathBuf>,
    notes: Vec<String>,
    warnings: Vec<String>,
    skipped_index_html: bool,
}

fn resolve_site_dir_target(
    template: Template,
    dir: Option<&Path>,
    site_dir: Option<&Path>,
    home: Option<&str>,
) -> Result<SiteDirPlan, String> {
    let mut notes = Vec::new();
    let mut warnings = Vec::new();

    if template != Template::StaticSite {
        if site_dir.is_some() {
            warnings.push(format!(
                "--site-dir is only used with --template static-site (ignored for '{}')",
                template.as_str()
            ));
        }
        return Ok(SiteDirPlan {
            target: None,
            notes,
            warnings,
            skipped_index_html: false,
        });
    }

    let default_site_dir = home
        .filter(|s| !s.is_empty())
        .map(|h| PathBuf::from(h).join(".config/stack/site"));

    if let Some(custom) = site_dir {
        if default_site_dir.as_deref() != Some(custom) {
            notes.push(format!(
                "Update volumes = [\"%h/.config/stack/site:/srv/static:ro,Z\"] in makeshack.toml to point at {} if it differs from ~/.config/stack/site.",
                custom.display()
            ));
        }
        return Ok(SiteDirPlan {
            target: Some(custom.to_path_buf()),
            notes,
            warnings,
            skipped_index_html: false,
        });
    }

    if dir.is_some() {
        notes.push(
            "Skipped index.html because --dir was set without --site-dir (leaving $HOME untouched). makeshack.toml expects ~/.config/stack/site/index.html; re-run with --site-dir <path> to scaffold it."
                .to_string(),
        );
        return Ok(SiteDirPlan {
            target: None,
            notes,
            warnings,
            skipped_index_html: true,
        });
    }

    match default_site_dir {
        Some(path) => Ok(SiteDirPlan {
            target: Some(path),
            notes,
            warnings,
            skipped_index_html: false,
        }),
        None => Err(
            "HOME is not set or empty (set HOME or pass --site-dir <path> / --dir <path>)"
                .to_string(),
        ),
    }
}

fn format_conflicts(conflicts: &[Conflict]) -> String {
    let mut has_replaceable = false;
    let mut out = String::from("refusing to overwrite existing target(s):");
    for conflict in conflicts {
        match conflict {
            Conflict::Directory(path) => {
                out.push_str(&format!(
                    "\n  - {} (is a directory; always refused, even with --force)",
                    path.display()
                ));
            }
            Conflict::File(path) => {
                has_replaceable = true;
                out.push_str(&format!("\n  - {} (file already exists)", path.display()));
            }
            Conflict::Symlink(path) => {
                has_replaceable = true;
                out.push_str(&format!(
                    "\n  - {} (symlink already exists)",
                    path.display()
                ));
            }
        }
    }
    if has_replaceable {
        out.push_str("\nRe-run with --force to overwrite existing files or symlinks.");
    }
    out
}

fn check_targets(targets: &[PlannedWrite], force: bool) -> Result<(), String> {
    let mut conflicts = Vec::new();
    for target in targets {
        match fs::symlink_metadata(&target.path) {
            Ok(meta) => {
                let ft = meta.file_type();
                if ft.is_dir() {
                    conflicts.push(Conflict::Directory(target.path.clone()));
                } else if !force {
                    if ft.is_symlink() {
                        conflicts.push(Conflict::Symlink(target.path.clone()));
                    } else {
                        conflicts.push(Conflict::File(target.path.clone()));
                    }
                }
            }
            Err(e) if e.kind() == ErrorKind::NotFound => {}
            Err(e) => {
                return Err(format!("failed to inspect {}: {e}", target.path.display()));
            }
        }
    }

    if conflicts.is_empty() {
        Ok(())
    } else {
        Err(format_conflicts(&conflicts))
    }
}

pub enum InitError {
    Usage(String),
    Runtime(String),
}

pub fn run_init(args: &InitArgs, home: Option<&str>) -> Result<InitOutcome, InitError> {
    let plan = resolve_site_dir_target(
        args.template,
        args.dir.as_deref(),
        args.site_dir.as_deref(),
        home,
    )
    .map_err(InitError::Usage)?;

    let target_dir = args.dir.as_deref().unwrap_or_else(|| Path::new("."));
    let manifest_path = args.dir.as_ref().map(|d| d.join("makeshack.toml"));
    let mut targets = vec![PlannedWrite {
        path: target_dir.join("makeshack.toml"),
        content: args.template.manifest().as_bytes(),
    }];
    if let Some(sdir) = plan.target {
        targets.push(PlannedWrite {
            path: sdir.join("index.html"),
            content: WELCOME_HTML.as_bytes(),
        });
    }

    // Pre-flight all targets before creating any directory or writing any file.
    check_targets(&targets, args.force).map_err(InitError::Runtime)?;

    let mut written = Vec::with_capacity(targets.len());
    for target in &targets {
        if let Some(parent) = target.path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent).map_err(|e| {
                    InitError::Runtime(format!("failed to create {}: {e}", parent.display()))
                })?;
            }
        }
        write_atomic(&target.path, target.content).map_err(InitError::Runtime)?;
        written.push(target.path.clone());
    }

    Ok(InitOutcome {
        written,
        notes: plan.notes,
        warnings: plan.warnings,
        manifest_path,
        skipped_index_html: plan.skipped_index_html,
    })
}

fn format_shell_path(path: &Path) -> String {
    let raw = path.display().to_string();
    let is_safe = !raw.is_empty()
        && raw.chars().all(|c| {
            c.is_ascii_alphanumeric() || matches!(c, '/' | '.' | '_' | '-' | '~' | '+' | '@' | ':')
        });
    if is_safe {
        raw
    } else {
        format!("'{}'", raw.replace('\'', "'\\''"))
    }
}

pub fn format_next_steps(
    template: Template,
    manifest_path: Option<&Path>,
    skipped_index_html: bool,
    style: &Style,
) -> Vec<String> {
    let apply_cmd = match manifest_path {
        Some(path) => format!("makeshack apply --config {}", format_shell_path(path)),
        None => "makeshack apply".to_string(),
    };
    let manifest_label = manifest_path
        .map(|path| path.display().to_string())
        .unwrap_or_else(|| "makeshack.toml".to_string());
    let dry_run_cmd = format!("{apply_cmd} --dry-run");
    let mut lines = Vec::new();
    match template {
        Template::StaticSite => {
            lines.push(style.dim("Next:").to_string());
            lines.push(format!("  {dry_run_cmd}"));
            lines.push(format!("  {apply_cmd}"));
            if skipped_index_html {
                lines.push(
                    style
                        .dim("  # Create ~/.config/stack/site/index.html (or re-run with --site-dir) first")
                        .to_string(),
                );
            }
            lines.push("  systemctl --user start caddy.service".to_string());
            lines.push(
                style
                    .dim("  # Open https://localhost:8443 (or curl -k https://localhost:8443)")
                    .to_string(),
            );
        }
        Template::App => {
            lines.push(format!(
                "Edit image, host, and (optional) env_files in {manifest_label} first."
            ));
            lines.push(style.dim("Next:").to_string());
            lines.push(format!("  {dry_run_cmd}"));
            lines.push(format!("  {apply_cmd}"));
        }
        Template::AppDb => {
            lines.push(format!(
                "Edit image, host, and env_files in {manifest_label} first (create ~/.config/stack/db.env with mode 0600)."
            ));
            lines.push(style.dim("Next:").to_string());
            lines.push(format!("  {dry_run_cmd}"));
            lines.push(format!("  {apply_cmd}"));
        }
        Template::MultiApp => {
            lines.push(format!(
                "Edit image, host, and env_files in {manifest_label} first (create ~/.config/stack/db.env and ~/.config/stack/api.env with mode 0600)."
            ));
            lines.push(style.dim("Next:").to_string());
            lines.push(format!("  {dry_run_cmd}"));
            lines.push(format!("  {apply_cmd}"));
        }
    }
    lines
}

pub fn print_outcome(template: Template, outcome: &InitOutcome, style: &Style) {
    for path in &outcome.written {
        println!("{} {}", style.green("WROTE"), path.display());
    }
    for warning in &outcome.warnings {
        println!("{}", style.warn("", warning));
    }
    for note in &outcome.notes {
        println!("{} {note}", style.dim("Note:"));
    }
    println!();
    for line in format_next_steps(
        template,
        outcome.manifest_path.as_deref(),
        outcome.skipped_index_html,
        style,
    ) {
        println!("{line}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::apply::{parse_stack, MANAGED_HEADER};
    use std::env;

    fn temp_test_dir(label: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        env::temp_dir().join(format!(
            "makeshack-init-{label}-{}-{nanos}",
            std::process::id()
        ))
    }

    #[test]
    fn all_embedded_templates_parse_cleanly() {
        for template in [
            Template::StaticSite,
            Template::App,
            Template::AppDb,
            Template::MultiApp,
        ] {
            parse_stack(template.manifest()).unwrap_or_else(|e| {
                panic!("template '{}' failed to parse: {e}", template.as_str())
            });
            assert!(
                !template.manifest().starts_with(MANAGED_HEADER),
                "template '{}' must not start with managed header",
                template.as_str()
            );
        }
    }

    #[test]
    fn welcome_html_is_small_and_has_no_external_resources() {
        assert!(
            WELCOME_HTML.len() < 16 * 1024,
            "welcome.html too large: {} bytes",
            WELCOME_HTML.len()
        );
        let lower = WELCOME_HTML.to_ascii_lowercase();
        for needle in [
            "<link", "<script", "http://", "https://", "@import", "url(http",
        ] {
            assert!(
                !lower.contains(needle),
                "welcome.html must not contain external reference '{needle}'"
            );
        }
    }

    #[test]
    fn run_init_writes_user_owned_static_site_to_custom_site_dir() {
        let base = temp_test_dir("static-site-custom");
        let dir = base.join("node");
        let site_dir = base.join("custom-site");
        let args = InitArgs {
            template: Template::StaticSite,
            dir: Some(dir.clone()),
            site_dir: Some(site_dir.clone()),
            force: false,
        };

        let outcome = run_init(&args, Some("/home/alice"))
            .ok()
            .expect("init should succeed");
        assert_eq!(outcome.written.len(), 2);

        let manifest = fs::read_to_string(dir.join("makeshack.toml")).unwrap();
        assert!(!manifest.starts_with(MANAGED_HEADER));
        let html = fs::read_to_string(site_dir.join("index.html")).unwrap();
        assert!(!html.starts_with(MANAGED_HEADER));
        assert!(html.to_ascii_lowercase().contains("node is live"));
        assert!(
            outcome
                .notes
                .iter()
                .any(|n| n.contains("volumes = [\"%h/.config/stack/site:/srv/static:ro,Z\"]")),
            "expected volumes reminder note, got {:?}",
            outcome.notes
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn run_init_succeeds_in_non_empty_dir_when_targets_do_not_exist() {
        let base = temp_test_dir("non-empty-dir");
        fs::create_dir_all(&base).unwrap();
        fs::write(base.join("README.txt"), "keep me\n").unwrap();

        let args = InitArgs {
            template: Template::App,
            dir: Some(base.clone()),
            site_dir: None,
            force: false,
        };
        let outcome = run_init(&args, None).ok().expect("init should succeed");
        assert_eq!(outcome.written, vec![base.join("makeshack.toml")]);
        assert!(base.join("README.txt").is_file());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn run_init_dir_without_site_dir_skips_home_and_emits_note() {
        let base = temp_test_dir("skip-home");
        let fake_home = base.join("fake-home");
        let dir = base.join("project");
        let args = InitArgs {
            template: Template::StaticSite,
            dir: Some(dir.clone()),
            site_dir: None,
            force: false,
        };

        let outcome = run_init(&args, Some(fake_home.to_str().unwrap()))
            .ok()
            .expect("init should succeed");
        assert_eq!(outcome.written, vec![dir.join("makeshack.toml")]);
        assert!(
            !fake_home.exists(),
            "init must not touch $HOME when --dir is set without --site-dir"
        );
        assert!(
            outcome
                .notes
                .iter()
                .any(|n| n.contains("~/.config/stack/site/index.html") && n.contains("--site-dir")),
            "expected skipped-index.html note, got {:?}",
            outcome.notes
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn run_init_fails_closed_lists_all_conflicts_and_leaves_no_partial_writes() {
        use std::os::unix::fs::symlink;

        let base = temp_test_dir("conflicts");
        let dir = base.join("node");
        let site_dir = base.join("site");
        fs::create_dir_all(&dir).unwrap();
        fs::create_dir_all(&site_dir).unwrap();

        let manifest_path = dir.join("makeshack.toml");
        let index_path = site_dir.join("index.html");
        fs::write(&manifest_path, "existing manifest\n").unwrap();
        symlink(base.join("missing-target"), &index_path).unwrap();

        let args = InitArgs {
            template: Template::StaticSite,
            dir: Some(dir.clone()),
            site_dir: Some(site_dir.clone()),
            force: false,
        };

        let err = match run_init(&args, Some("/home/alice")) {
            Err(InitError::Runtime(msg)) => msg,
            _ => panic!("expected runtime conflict error"),
        };
        assert!(err.contains(&manifest_path.display().to_string()));
        assert!(err.contains(&index_path.display().to_string()));
        assert!(err.contains("--force"));
        assert_eq!(
            fs::read_to_string(&manifest_path).unwrap(),
            "existing manifest\n"
        );

        // Also ensure a non-existent first target dir is NOT created when a later target conflicts.
        let uncreated_dir = base.join("should-not-exist");
        let args_later = InitArgs {
            template: Template::StaticSite,
            dir: Some(uncreated_dir.clone()),
            site_dir: Some(site_dir.clone()),
            force: false,
        };
        assert!(matches!(
            run_init(&args_later, Some("/home/alice")),
            Err(InitError::Runtime(_))
        ));
        assert!(
            !uncreated_dir.exists(),
            "parent dir must not be created when pre-flight fails on a later target"
        );

        // With --force, regular file and dangling symlink are overwritten cleanly.
        let args_force = InitArgs {
            force: true,
            ..args
        };
        let outcome = run_init(&args_force, Some("/home/alice"))
            .ok()
            .expect("init --force should overwrite regular files and symlinks");
        assert_eq!(outcome.written.len(), 2);
        assert!(fs::symlink_metadata(&index_path).unwrap().is_file());
        assert!(fs::read_to_string(&index_path)
            .unwrap()
            .to_ascii_lowercase()
            .contains("node is live"));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn run_init_always_refuses_directory_target_even_with_force() {
        let base = temp_test_dir("dir-target");
        let manifest_dir = base.join("makeshack.toml");
        fs::create_dir_all(&manifest_dir).unwrap();

        let args = InitArgs {
            template: Template::App,
            dir: Some(base.clone()),
            site_dir: None,
            force: true,
        };
        let err = match run_init(&args, Some("/home/alice")) {
            Err(InitError::Runtime(msg)) => msg,
            _ => panic!("expected runtime error for directory target"),
        };
        assert!(err.contains("directory"));
        assert!(manifest_dir.is_dir());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn next_steps_mention_expected_env_files() {
        let style = Style::plain();
        let app_db = format_next_steps(Template::AppDb, None, false, &style).join("\n");
        assert!(app_db.contains("~/.config/stack/db.env"));
        assert!(app_db.contains("  makeshack apply --dry-run"));
        assert!(!app_db.contains("--config"));

        let multi = format_next_steps(Template::MultiApp, None, false, &style).join("\n");
        assert!(multi.contains("~/.config/stack/db.env"));
        assert!(multi.contains("~/.config/stack/api.env"));

        let site = format_next_steps(Template::StaticSite, None, false, &style).join("\n");
        assert!(site.contains("  makeshack apply --dry-run"));
        assert!(site.contains("  makeshack apply"));
        assert!(!site.contains("--config"));
        assert!(!site.contains("Create ~/.config/stack/site/index.html"));
        assert!(site.contains("systemctl --user start caddy.service"));
        assert!(site.contains("https://localhost:8443"));
    }

    #[test]
    fn next_steps_include_config_flag_and_skipped_index_reminder() {
        let style = Style::plain();
        let cfg = Path::new("/tmp/test-site/makeshack.toml");

        let site_skipped = format_next_steps(Template::StaticSite, Some(cfg), true, &style);
        let joined = site_skipped.join("\n");
        assert!(joined.contains("makeshack apply --config /tmp/test-site/makeshack.toml --dry-run"));
        assert!(joined.contains("makeshack apply --config /tmp/test-site/makeshack.toml\n"));
        let reminder_idx = site_skipped
            .iter()
            .position(|l| l.contains("~/.config/stack/site/index.html") && l.contains("--site-dir"))
            .expect("expected index.html reminder before start command");
        let start_idx = site_skipped
            .iter()
            .position(|l| l.contains("systemctl --user start caddy.service"))
            .expect("expected caddy start command");
        assert!(reminder_idx < start_idx);

        let app = format_next_steps(Template::App, Some(cfg), false, &style).join("\n");
        assert!(app.contains("in /tmp/test-site/makeshack.toml first."));
        assert!(app.contains("makeshack apply --config /tmp/test-site/makeshack.toml --dry-run"));
        assert!(app.contains("makeshack apply --config /tmp/test-site/makeshack.toml"));
        assert!(!app.contains("index.html"));

        let app_db = format_next_steps(Template::AppDb, Some(cfg), false, &style).join("\n");
        assert!(app_db.contains("in /tmp/test-site/makeshack.toml first"));
        let multi = format_next_steps(Template::MultiApp, Some(cfg), false, &style).join("\n");
        assert!(multi.contains("in /tmp/test-site/makeshack.toml first"));

        let spaced = Path::new("/tmp/my site/makeshack.toml");
        let spaced_out = format_next_steps(Template::App, Some(spaced), false, &style).join("\n");
        assert!(spaced_out.contains("makeshack apply --config '/tmp/my site/makeshack.toml'"));

        let quoted = Path::new("/tmp/bob's site/makeshack.toml");
        let quoted_out = format_next_steps(Template::App, Some(quoted), false, &style).join("\n");
        assert!(
            quoted_out.contains("makeshack apply --config '/tmp/bob'\\''s site/makeshack.toml'")
        );
    }
}
