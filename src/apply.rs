use serde::Deserialize;
use std::fs;
use std::path::Path;
use std::process::Command;

pub const MANAGED_HEADER: &str = "# managed-by: makeshack\n";

#[derive(Debug, Deserialize)]
pub struct StackConfig {
    pub network: String,
    pub postgres: PostgresConfig,
    pub app: AppConfig,
    pub caddy: CaddyConfig,
}

#[derive(Debug, Deserialize)]
pub struct PostgresConfig {
    pub image: String,
    pub user: String,
    pub database: String,
    pub volume: String,
}

#[derive(Debug, Deserialize)]
pub struct AppConfig {
    pub name: String,
    pub description: String,
    pub image: String,
    pub port: u16,
    pub volume: String,
    pub mount_path: String,
}

#[derive(Debug, Deserialize)]
pub struct CaddyConfig {
    pub image: String,
    pub host: String,
    pub publish_port: String,
    pub tls: Option<String>,
    #[serde(default)]
    pub disable_redirects: bool,
    pub volume: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TargetKind {
    Systemd,
    Stack,
}

#[derive(Debug)]
pub struct RenderedFile {
    pub kind: TargetKind,
    pub filename: String,
    pub content: String,
}

fn with_header(body: String) -> String {
    format!("{MANAGED_HEADER}{body}")
}

fn render_volume(name: &str) -> String {
    with_header(format!("[Volume]\nVolumeName={name}\n"))
}

fn render_network(name: &str) -> String {
    with_header(format!("[Network]\nNetworkName={name}\n"))
}

fn render_postgres(cfg: &StackConfig) -> String {
    let p = &cfg.postgres;
    with_header(format!(
        "[Unit]\n\
Description=Makeshack PostgreSQL\n\
\n\
[Container]\n\
Image={image}\n\
ContainerName=postgres\n\
Network={net}.network\n\
Volume={vol}.volume:/var/lib/postgresql/data\n\
Environment=POSTGRES_USER={user}\n\
Environment=POSTGRES_DB={db}\n\
EnvironmentFile=%h/.config/stack/postgres.env\n\
HealthCmd=pg_isready -U {user} -d {db}\n\
HealthInterval=10s\n\
HealthRetries=5\n\
HealthStartPeriod=15s\n\
\n\
[Service]\n\
Restart=always\n\
\n\
[Install]\n\
WantedBy=default.target\n",
        image = p.image,
        net = cfg.network,
        vol = p.volume,
        user = p.user,
        db = p.database,
    ))
}

fn render_app(cfg: &StackConfig) -> String {
    let a = &cfg.app;
    with_header(format!(
        "[Unit]\n\
Description={desc}\n\
After=postgres.service\n\
Requires=postgres.service\n\
\n\
[Container]\n\
Image={image}\n\
ContainerName={name}\n\
Network={net}.network\n\
Volume={vol}.volume:{mount}\n\
Environment=RAILS_ENV=production\n\
Environment=HTTP_PORT={port}\n\
Environment=RAILS_LOG_TO_STDOUT=true\n\
EnvironmentFile=%h/.config/stack/{name}.env\n\
\n\
[Service]\n\
Restart=always\n\
RestartSec=3\n\
\n\
[Install]\n\
WantedBy=default.target\n",
        desc = a.description,
        image = a.image,
        name = a.name,
        net = cfg.network,
        vol = a.volume,
        mount = a.mount_path,
        port = a.port,
    ))
}

fn render_caddy_unit(cfg: &StackConfig) -> String {
    let c = &cfg.caddy;
    with_header(format!(
        "[Unit]\n\
Description=Makeshack Caddy\n\
After={app}.service\n\
\n\
[Container]\n\
Image={image}\n\
ContainerName=caddy\n\
Network={net}.network\n\
PublishPort={pub_port}\n\
Volume=%h/.config/stack/Caddyfile:/etc/caddy/Caddyfile:ro\n\
Volume={vol}.volume:/data\n\
\n\
[Service]\n\
Restart=always\n\
\n\
[Install]\n\
WantedBy=default.target\n",
        app = cfg.app.name,
        image = c.image,
        net = cfg.network,
        pub_port = c.publish_port,
        vol = c.volume,
    ))
}

fn render_caddyfile(cfg: &StackConfig) -> String {
    let c = &cfg.caddy;
    let mut global = String::from("{\n\tadmin off\n");
    if c.disable_redirects {
        global.push_str("\tauto_https disable_redirects\n");
    }
    global.push_str("}\n\n");

    let mut site = format!("{host} {{\n", host = c.host);
    if let Some(tls) = &c.tls {
        site.push_str(&format!("\ttls {tls}\n"));
    }
    site.push_str(&format!(
        "\treverse_proxy {app}:{port}\n}}\n",
        app = cfg.app.name,
        port = cfg.app.port
    ));

    with_header(format!("{global}{site}"))
}

pub fn render_all(cfg: &StackConfig) -> Vec<RenderedFile> {
    vec![
        RenderedFile {
            kind: TargetKind::Systemd,
            filename: format!("{}.network", cfg.network),
            content: render_network(&cfg.network),
        },
        RenderedFile {
            kind: TargetKind::Systemd,
            filename: format!("{}.volume", cfg.postgres.volume),
            content: render_volume(&cfg.postgres.volume),
        },
        RenderedFile {
            kind: TargetKind::Systemd,
            filename: format!("{}.volume", cfg.app.volume),
            content: render_volume(&cfg.app.volume),
        },
        RenderedFile {
            kind: TargetKind::Systemd,
            filename: format!("{}.volume", cfg.caddy.volume),
            content: render_volume(&cfg.caddy.volume),
        },
        RenderedFile {
            kind: TargetKind::Systemd,
            filename: "postgres.container".to_string(),
            content: render_postgres(cfg),
        },
        RenderedFile {
            kind: TargetKind::Systemd,
            filename: format!("{}.container", cfg.app.name),
            content: render_app(cfg),
        },
        RenderedFile {
            kind: TargetKind::Systemd,
            filename: "caddy.container".to_string(),
            content: render_caddy_unit(cfg),
        },
        RenderedFile {
            kind: TargetKind::Stack,
            filename: "Caddyfile".to_string(),
            content: render_caddyfile(cfg),
        },
    ]
}

pub fn run_apply(
    config_path: &Path,
    systemd_dir: &Path,
    stack_dir: &Path,
    dry_run: bool,
    force: bool,
    reload: bool,
) -> Result<(), String> {
    let raw = fs::read_to_string(config_path)
        .map_err(|e| format!("failed to read {}: {e}", config_path.display()))?;
    let cfg: StackConfig = toml::from_str(&raw)
        .map_err(|e| format!("failed to parse {}: {e}", config_path.display()))?;

    let files = render_all(&cfg);

    // Pre-flight check: refuse to overwrite unmanaged files unless --force
    for file in &files {
        let dir = match file.kind {
            TargetKind::Systemd => systemd_dir,
            TargetKind::Stack => stack_dir,
        };
        let dest = dir.join(&file.filename);
        if dest.exists() {
            let existing = fs::read_to_string(&dest)
                .map_err(|e| format!("failed to read existing {}: {e}", dest.display()))?;
            if !existing.starts_with(MANAGED_HEADER) && !force {
                return Err(format!(
                    "refusing to overwrite unmanaged file {} (pass --force to adopt it)",
                    dest.display()
                ));
            }
        }
    }

    if !dry_run {
        fs::create_dir_all(systemd_dir)
            .map_err(|e| format!("failed to create {}: {e}", systemd_dir.display()))?;
        fs::create_dir_all(stack_dir)
            .map_err(|e| format!("failed to create {}: {e}", stack_dir.display()))?;
    }

    let mut systemd_changed = false;
    for file in &files {
        let dir = match file.kind {
            TargetKind::Systemd => systemd_dir,
            TargetKind::Stack => stack_dir,
        };
        let dest = dir.join(&file.filename);
        let unchanged = fs::read_to_string(&dest).ok().as_deref() == Some(file.content.as_str());

        if unchanged {
            println!("UNCHANGED {}", dest.display());
            continue;
        }

        if dry_run {
            println!("WOULD WRITE {}", dest.display());
        } else {
            fs::write(&dest, &file.content)
                .map_err(|e| format!("failed to write {}: {e}", dest.display()))?;
            println!("WROTE {}", dest.display());
            if file.kind == TargetKind::Systemd {
                systemd_changed = true;
            }
        }
    }

    if !dry_run && reload && systemd_changed {
        let out = Command::new("systemctl")
            .args(["--user", "daemon-reload"])
            .output()
            .map_err(|e| format!("failed to run systemctl --user daemon-reload: {e}"))?;
        if !out.status.success() {
            return Err(format!(
                "systemctl --user daemon-reload failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
        println!("RELOADED systemd user daemon");
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_demo_fixtures_byte_for_byte() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let raw = fs::read_to_string(root.join("makeshack.toml"))
            .expect("makeshack.toml should be readable");
        let cfg: StackConfig = toml::from_str(&raw).expect("makeshack.toml should parse");

        let rendered = render_all(&cfg);
        assert_eq!(rendered.len(), 8);

        for file in rendered {
            assert!(
                file.content.starts_with(MANAGED_HEADER),
                "{} missing managed header",
                file.filename
            );
            let body = file.content.strip_prefix(MANAGED_HEADER).unwrap();

            let fixture_path = match file.kind {
                TargetKind::Systemd => root.join("tests/fixtures/demo/systemd").join(&file.filename),
                TargetKind::Stack => root.join("tests/fixtures/demo/stack").join(&file.filename),
            };
            let expected = fs::read_to_string(&fixture_path)
                .unwrap_or_else(|e| panic!("missing fixture {}: {e}", fixture_path.display()));

            assert_eq!(
                body, expected,
                "mismatch for {} against {}",
                file.filename,
                fixture_path.display()
            );
        }
    }
}