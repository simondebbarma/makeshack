use crate::apply::{
    is_path_mount, validate_unit_key, with_header, CaddyIr, NetworkIr, ServiceIr, StackIr, VolumeIr,
};
use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;
use std::process::Command;

fn default_true() -> bool {
    true
}

fn default_remote() -> String {
    "backups".to_string()
}

fn default_schedule() -> String {
    "daily".to_string()
}

fn default_randomized_delay() -> String {
    "15m".to_string()
}

fn default_postgres_password_env() -> String {
    "POSTGRES_PASSWORD".to_string()
}

fn default_ready_timeout_secs() -> u32 {
    30
}

fn default_expect_status() -> u16 {
    200
}

fn default_timeout_secs() -> u32 {
    30
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BackupConfig {
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default = "default_remote")]
    pub remote: String,
    #[serde(default = "default_true")]
    pub include_rclone_conf: bool,
    #[serde(default = "default_schedule")]
    pub schedule: String,
    #[serde(default = "default_randomized_delay")]
    pub randomized_delay: String,
    #[serde(default = "default_true")]
    pub persistent: bool,
    #[serde(default)]
    pub exclude_volumes: Vec<String>,
    #[serde(default)]
    pub paths: Vec<String>,
    #[serde(default)]
    pub exclude_paths: Vec<String>,
    #[serde(default)]
    pub databases: BTreeMap<String, BackupDatabaseConfig>,
    #[serde(default)]
    pub images: BTreeMap<String, BackupImageConfig>,
    #[serde(default)]
    pub healthchecks: Vec<BackupHealthcheckConfig>,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum BackupDatabaseConfig {
    Postgres(PostgresDatabaseConfig),
    Command(CommandDatabaseConfig),
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PostgresDatabaseConfig {
    pub service: String,
    pub user: Option<String>,
    pub database: Option<String>,
    #[serde(default = "default_postgres_password_env")]
    pub password_env: String,
    #[serde(default = "default_ready_timeout_secs")]
    pub ready_timeout_secs: u32,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CommandDatabaseConfig {
    pub service: String,
    pub dump_cmd: Vec<String>,
    pub restore_cmd: Vec<String>,
    #[serde(default)]
    pub ready_cmd: Option<Vec<String>>,
    #[serde(default = "default_ready_timeout_secs")]
    pub ready_timeout_secs: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ImageStrategy {
    File,
    Save,
    Skip,
}

impl ImageStrategy {
    fn as_str(self) -> &'static str {
        match self {
            ImageStrategy::File => "file",
            ImageStrategy::Save => "save",
            ImageStrategy::Skip => "skip",
        }
    }
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BackupImageConfig {
    pub service: String,
    #[serde(default)]
    pub strategy: Option<ImageStrategy>,
    #[serde(default)]
    pub archive: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BackupHealthcheckConfig {
    pub url: String,
    #[serde(default)]
    pub insecure: bool,
    #[serde(default = "default_expect_status")]
    pub expect_status: u16,
    #[serde(default = "default_timeout_secs")]
    pub timeout_secs: u32,
    #[serde(default)]
    pub service: Option<String>,
}

#[derive(Debug, Clone)]
pub struct BackupServiceIr {
    pub container_name: String,
    pub image: String,
}

#[derive(Debug, Clone)]
pub struct BackupImageIr {
    pub service: String,
    pub image: String,
    pub strategy: ImageStrategy,
    pub archive: Option<String>,
}

#[derive(Debug, Clone)]
pub enum BackupDatabaseIr {
    Postgres {
        container_name: String,
        user: String,
        database: String,
        password_env: String,
        ready_timeout_secs: u32,
    },
    Command {
        container_name: String,
        ready_timeout_secs: u32,
        dump_cmd: Vec<String>,
        restore_cmd: Vec<String>,
        ready_cmd: Vec<String>,
    },
}

#[derive(Debug, Clone)]
pub struct BackupHealthcheckIr {
    pub url: String,
    pub insecure: bool,
    pub expect_status: u16,
    pub timeout_secs: u32,
    pub service: Option<String>,
}

#[derive(Debug, Clone)]
pub struct BackupIr {
    pub remote: String,
    pub include_rclone_conf: bool,
    pub schedule: String,
    pub randomized_delay: String,
    pub persistent: bool,
    pub services: BTreeMap<String, BackupServiceIr>,
    pub caddy_image: Option<String>,
    pub volumes: BTreeMap<String, String>,
    pub excluded_volumes: BTreeMap<String, String>,
    pub env_files: Vec<String>,
    pub stack_files: Vec<String>,
    pub paths: Vec<String>,
    pub units: Vec<String>,
    pub images: BTreeMap<String, BackupImageIr>,
    pub databases: BTreeMap<String, BackupDatabaseIr>,
    pub healthchecks: Vec<BackupHealthcheckIr>,
    pub notes: Vec<String>,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BackupTargetKind {
    Stack,
    SystemdUser,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackupRenderedFile {
    pub kind: BackupTargetKind,
    pub filename: String,
    pub content: String,
}

fn validate_spec_chars(field: &str, value: &str) -> Result<(), String> {
    if value.contains(['\t', '\n', '\r', '\0']) {
        return Err(format!(
            "{field}: must not contain tabs, newlines, or NUL bytes"
        ));
    }
    Ok(())
}

fn validate_spec_non_empty(field: &str, value: &str) -> Result<(), String> {
    validate_spec_chars(field, value)?;
    if value.is_empty() {
        return Err(format!("{field}: must not be empty"));
    }
    Ok(())
}

fn validate_schedule_field(field: &str, value: &str) -> Result<(), String> {
    validate_spec_non_empty(field, value)?;
    if value.contains('%') {
        return Err(format!("{field}: must not contain '%'"));
    }
    Ok(())
}

fn validate_env_var_name(field: &str, value: &str) -> Result<(), String> {
    validate_spec_non_empty(field, value)?;
    let mut chars = value.chars();
    let first_ok = chars
        .next()
        .is_some_and(|c| c.is_ascii_alphabetic() || c == '_');
    let rest_ok = chars.all(|c| c.is_ascii_alphanumeric() || c == '_');
    if !first_ok || !rest_ok {
        return Err(format!(
            "{field} '{value}': must match ^[A-Za-z_][A-Za-z0-9_]*$"
        ));
    }
    Ok(())
}

fn validate_backup_path(field: &str, value: &str) -> Result<(), String> {
    validate_spec_non_empty(field, value)?;
    if value.contains('\\') {
        return Err(format!("{field} '{value}': must not contain '\\'"));
    }
    let prefix_ok = value.starts_with('/')
        || value
            .strip_prefix("%h/")
            .is_some_and(|rest| !rest.is_empty());
    if !prefix_ok {
        return Err(format!("{field} '{value}': must be absolute or '%h/...'"));
    }
    if value.split('/').any(|seg| seg == "..") {
        return Err(format!("{field} '{value}': must not contain '..' segments"));
    }
    Ok(())
}

fn validate_healthcheck_url(field: &str, value: &str) -> Result<(), String> {
    validate_spec_non_empty(field, value)?;
    if value.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err(format!(
            "{field}: must not contain whitespace or control characters"
        ));
    }
    let rest = value
        .strip_prefix("http://")
        .or_else(|| value.strip_prefix("https://"))
        .ok_or_else(|| format!("{field} '{value}': must start with http:// or https://"))?;
    if rest.is_empty() || rest.starts_with('/') {
        return Err(format!("{field} '{value}': must include a host"));
    }
    Ok(())
}

fn validate_optional_sentinel(field: &str, value: &str) -> Result<(), String> {
    validate_spec_non_empty(field, value)?;
    if value == "-" {
        return Err(format!(
            "{field}: literal '-' is reserved as the backup.spec sentinel"
        ));
    }
    Ok(())
}

fn validate_cmd_argv(field: &str, args: &[String]) -> Result<(), String> {
    if args.is_empty() {
        return Err(format!("{field}: must not be empty"));
    }
    for (i, arg) in args.iter().enumerate() {
        validate_spec_non_empty(&format!("{field}[{i}]"), arg)?;
    }
    Ok(())
}

fn normalize_path_for_match(path: &str) -> String {
    let is_abs = path.starts_with('/');
    let mut parts: Vec<&str> = Vec::new();
    for seg in path.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        parts.push(seg);
    }
    if is_abs {
        if parts.is_empty() {
            "/".to_string()
        } else {
            format!("/{}", parts.join("/"))
        }
    } else if parts.is_empty() {
        ".".to_string()
    } else {
        parts.join("/")
    }
}

fn resolve_postgres_field(
    prefix: &str,
    field: &str,
    env_key: &str,
    explicit: Option<&str>,
    service_key: &str,
    svc_env: &[(String, String)],
) -> Result<String, String> {
    if let Some(val) = explicit {
        validate_unit_key(&format!("{prefix}.{field}"), val)?;
        return Ok(val.to_string());
    }
    if let Some((_, val)) = svc_env.iter().find(|(k, _)| k == env_key) {
        validate_unit_key(&format!("[services.{service_key}].env.{env_key}"), val)?;
        return Ok(val.clone());
    }
    Err(format!(
        "{prefix}: missing '{field}' (env_files are intentionally not inspected — set '{field}' directly under {prefix} or inline in [services.{service_key}].env)"
    ))
}

/// The database a container image runs, judged by the image's name.
fn database_image_kind(image: &str) -> Option<&'static str> {
    let without_digest = image.split('@').next().unwrap_or(image);
    let name = without_digest.rsplit('/').next().unwrap_or(without_digest);
    match name.split(':').next().unwrap_or(name) {
        "postgres" | "postgresql" | "postgis" | "pgvector" | "timescaledb" | "timescaledb-ha" => {
            Some("Postgres")
        }
        "mysql" | "mysql-server" | "percona" | "percona-server" => Some("MySQL"),
        "mariadb" => Some("MariaDB"),
        "mongo" | "mongodb" | "mongodb-community-server" => Some("MongoDB"),
        "redis" | "redis-stack" | "redis-stack-server" => Some("Redis"),
        "valkey" => Some("Valkey"),
        _ => None,
    }
}

pub(crate) fn lower_backup(
    cfg: &BackupConfig,
    networks: &BTreeMap<String, NetworkIr>,
    volumes: &BTreeMap<String, VolumeIr>,
    services: &BTreeMap<String, ServiceIr>,
    caddy: Option<&CaddyIr>,
) -> Result<Option<BackupIr>, String> {
    if !cfg.enabled {
        return Ok(None);
    }

    validate_unit_key("[backup].remote", &cfg.remote)?;
    validate_schedule_field("[backup].schedule", &cfg.schedule)?;
    validate_schedule_field("[backup].randomized_delay", &cfg.randomized_delay)?;

    let mut excluded_volumes: BTreeMap<String, String> = BTreeMap::new();
    for vol_key in &cfg.exclude_volumes {
        validate_spec_non_empty("[backup].exclude_volumes", vol_key)?;
        if !volumes.contains_key(vol_key) {
            return Err(format!(
                "[backup].exclude_volumes: references undeclared volume '{vol_key}'"
            ));
        }
        excluded_volumes
            .entry(vol_key.clone())
            .or_insert_with(|| "explicit".to_string());
    }

    let mut explicit_paths: BTreeSet<String> = BTreeSet::new();
    let mut explicit_path_norms: BTreeSet<String> = BTreeSet::new();
    for path in &cfg.paths {
        validate_backup_path("[backup].paths", path)?;
        let norm = normalize_path_for_match(path);
        match norm.as_str() {
            "%h/.config/stack" => {
                return Err(format!(
                    "[backup].paths '{path}': must not include %h/.config/stack (duplicates files/stack/*; list specific subdirectories instead)"
                ));
            }
            "%h/.config" | "%h" => {
                return Err(format!(
                    "[backup].paths '{path}': must not include {norm} (sweeps $HOME and duplicates files/stack/*)"
                ));
            }
            "/" => {
                return Err(format!(
                    "[backup].paths '{path}': must not include '/' (sweeps the entire root filesystem)"
                ));
            }
            _ => {}
        }
        if explicit_path_norms.insert(norm.clone()) {
            explicit_paths.insert(norm);
        }
    }

    let mut excluded_path_norms: BTreeSet<String> = BTreeSet::new();
    for path in &cfg.exclude_paths {
        validate_backup_path("[backup].exclude_paths", path)?;
        excluded_path_norms.insert(normalize_path_for_match(path));
    }

    let mut notes = Vec::new();
    let mut warnings = Vec::new();

    // Databases (Postgres auto-excludes matching named volumes)
    let mut databases: BTreeMap<String, BackupDatabaseIr> = BTreeMap::new();
    for (db_id, db_cfg) in &cfg.databases {
        let prefix = format!("[backup.databases.{db_id}]");
        validate_unit_key(&prefix, db_id)?;
        match db_cfg {
            BackupDatabaseConfig::Postgres(pg) => {
                validate_spec_non_empty(&format!("{prefix}.service"), &pg.service)?;
                let svc = services.get(&pg.service).ok_or_else(|| {
                    format!("{prefix}: references undeclared service '{}'", pg.service)
                })?;
                let user = resolve_postgres_field(
                    &prefix,
                    "user",
                    "POSTGRES_USER",
                    pg.user.as_deref(),
                    &pg.service,
                    &svc.env,
                )?;
                let database = resolve_postgres_field(
                    &prefix,
                    "database",
                    "POSTGRES_DB",
                    pg.database.as_deref(),
                    &pg.service,
                    &svc.env,
                )?;
                validate_env_var_name(&format!("{prefix}.password_env"), &pg.password_env)?;
                if pg.ready_timeout_secs == 0 {
                    return Err(format!("{prefix}.ready_timeout_secs: must be >= 1"));
                }

                for spec in &svc.volumes {
                    let Some((src, rest)) = spec.split_once(':') else {
                        continue;
                    };
                    if is_path_mount(src) {
                        continue;
                    }
                    let raw_dest = rest.split(':').next().unwrap_or("");
                    let dest = normalize_path_for_match(raw_dest);
                    if dest == "/var/lib/postgresql" || dest == "/var/lib/postgresql/data" {
                        let reason = format!("database:{db_id}");
                        if let std::collections::btree_map::Entry::Vacant(e) =
                            excluded_volumes.entry(src.to_string())
                        {
                            e.insert(reason.clone());
                            notes.push(format!(
                                "auto-excluded volume '{src}' on service '{}' ({reason})",
                                pg.service
                            ));
                        }
                    }
                }

                databases.insert(
                    db_id.clone(),
                    BackupDatabaseIr::Postgres {
                        container_name: svc.container_name.clone(),
                        user,
                        database,
                        password_env: pg.password_env.clone(),
                        ready_timeout_secs: pg.ready_timeout_secs,
                    },
                );
            }
            BackupDatabaseConfig::Command(cmd) => {
                validate_spec_non_empty(&format!("{prefix}.service"), &cmd.service)?;
                let svc = services.get(&cmd.service).ok_or_else(|| {
                    format!("{prefix}: references undeclared service '{}'", cmd.service)
                })?;
                validate_cmd_argv(&format!("{prefix}.dump_cmd"), &cmd.dump_cmd)?;
                validate_cmd_argv(&format!("{prefix}.restore_cmd"), &cmd.restore_cmd)?;
                let ready_cmd = match &cmd.ready_cmd {
                    Some(args) => {
                        validate_cmd_argv(&format!("{prefix}.ready_cmd"), args)?;
                        args.clone()
                    }
                    None => Vec::new(),
                };
                if cmd.ready_timeout_secs == 0 {
                    return Err(format!("{prefix}.ready_timeout_secs: must be >= 1"));
                }

                databases.insert(
                    db_id.clone(),
                    BackupDatabaseIr::Command {
                        container_name: svc.container_name.clone(),
                        ready_timeout_secs: cmd.ready_timeout_secs,
                        dump_cmd: cmd.dump_cmd.clone(),
                        restore_cmd: cmd.restore_cmd.clone(),
                        ready_cmd,
                    },
                );
            }
        }
    }

    // Services & caddy images (ensure no spec delimiters leak in from outside [backup])
    let mut backup_services: BTreeMap<String, BackupServiceIr> = BTreeMap::new();
    let mut env_files_set: BTreeSet<String> = BTreeSet::new();
    for (svc_key, svc) in services {
        validate_spec_non_empty(&format!("[services.{svc_key}].image"), &svc.image)?;
        for ef in &svc.env_files {
            validate_backup_path(&format!("[services.{svc_key}].env_files"), ef)?;
            env_files_set.insert(ef.clone());
        }
        backup_services.insert(
            svc_key.clone(),
            BackupServiceIr {
                container_name: svc.container_name.clone(),
                image: svc.image.clone(),
            },
        );
    }

    let caddy_image = match caddy {
        Some(c) => {
            validate_spec_non_empty("[caddy].image", &c.image)?;
            Some(c.image.clone())
        }
        None => None,
    };

    // Images policy
    let mut images: BTreeMap<String, BackupImageIr> = BTreeMap::new();
    let mut covered_image_services: BTreeMap<String, String> = BTreeMap::new();
    for (img_key, img_cfg) in &cfg.images {
        let prefix = format!("[backup.images.{img_key}]");
        validate_unit_key(&prefix, img_key)?;
        validate_spec_non_empty(&format!("{prefix}.service"), &img_cfg.service)?;
        let svc = services.get(&img_cfg.service).ok_or_else(|| {
            format!(
                "{prefix}: references undeclared service '{}'",
                img_cfg.service
            )
        })?;
        if let Some(prev_key) = covered_image_services.get(&img_cfg.service) {
            return Err(format!(
                "{prefix}: duplicate image policy for service '{}' (already configured by [backup.images.{prev_key}])",
                img_cfg.service
            ));
        }
        let strategy = match (img_cfg.strategy, img_cfg.archive.as_deref()) {
            (Some(s), _) => s,
            (None, Some(_)) => ImageStrategy::File,
            (None, None) => {
                return Err(format!(
                    "{prefix}: must set 'strategy' (\"file\", \"save\", or \"skip\") or 'archive'"
                ));
            }
        };
        let archive = match (strategy, &img_cfg.archive) {
            (ImageStrategy::File, Some(a)) => {
                validate_optional_sentinel(&format!("{prefix}.archive"), a)?;
                validate_backup_path(&format!("{prefix}.archive"), a)?;
                Some(a.clone())
            }
            (ImageStrategy::File, None) => {
                return Err(format!("{prefix}: strategy \"file\" requires 'archive'"));
            }
            (ImageStrategy::Save | ImageStrategy::Skip, Some(_)) => {
                return Err(format!(
                    "{prefix}: strategy \"{}\" must not set 'archive'",
                    strategy.as_str()
                ));
            }
            (ImageStrategy::Save | ImageStrategy::Skip, None) => None,
        };

        covered_image_services.insert(img_cfg.service.clone(), img_key.clone());
        images.insert(
            img_key.clone(),
            BackupImageIr {
                service: img_cfg.service.clone(),
                image: svc.image.clone(),
                strategy,
                archive,
            },
        );
    }

    for (svc_key, svc) in services {
        if svc.image.starts_with("localhost/") && !covered_image_services.contains_key(svc_key) {
            warnings.push(format!(
                "service '{svc_key}' uses local image '{}' without a [backup.images.*] policy",
                svc.image
            ));
        }
    }

    // Databases without an entry: their files are copied while they are in use
    for (svc_key, svc) in services {
        let Some(kind) = database_image_kind(&svc.image) else {
            continue;
        };
        let declared = cfg.databases.values().any(|db| match db {
            BackupDatabaseConfig::Postgres(pg) => &pg.service == svc_key,
            BackupDatabaseConfig::Command(cmd) => &cmd.service == svc_key,
        });
        if declared {
            continue;
        }
        let data = svc.volumes.iter().find_map(|spec| {
            let mut parts = spec.split(':');
            let src = parts.next()?;
            let read_only = parts
                .nth(1)
                .is_some_and(|o| o.split(',').any(|o| o == "ro"));
            let excluded = if is_path_mount(src) {
                excluded_path_norms.contains(&normalize_path_for_match(src))
            } else {
                excluded_volumes.contains_key(src)
            };
            (!read_only && !excluded).then_some(src)
        });
        if let Some(src) = data {
            let hint = if kind == "Postgres" {
                "kind = \"postgres\""
            } else {
                "kind = \"command\""
            };
            warnings.push(format!(
                "service '{svc_key}' runs {kind} without a [backup.databases.*] entry, so '{src}' is copied while the database uses it and may not work after a restore — add an entry with {hint}"
            ));
        }
    }

    // Healthchecks
    let mut healthchecks: Vec<BackupHealthcheckIr> = Vec::with_capacity(cfg.healthchecks.len());
    for (idx, hc) in cfg.healthchecks.iter().enumerate() {
        let prefix = format!("[[backup.healthchecks]][{idx}]");
        validate_healthcheck_url(&format!("{prefix}.url"), &hc.url)?;
        if !(100..=599).contains(&hc.expect_status) {
            return Err(format!(
                "{prefix}.expect_status: must be in 100..=599 (got {})",
                hc.expect_status
            ));
        }
        if hc.timeout_secs == 0 {
            return Err(format!("{prefix}.timeout_secs: must be >= 1"));
        }
        let service = match &hc.service {
            Some(s) => {
                validate_optional_sentinel(&format!("{prefix}.service"), s)?;
                let valid_caddy = s == "caddy" && caddy.is_some();
                if !services.contains_key(s) && !valid_caddy {
                    return Err(format!("{prefix}: references undeclared service '{s}'"));
                }
                Some(s.clone())
            }
            None => None,
        };
        healthchecks.push(BackupHealthcheckIr {
            url: hc.url.clone(),
            insecure: hc.insecure,
            expect_status: hc.expect_status,
            timeout_secs: hc.timeout_secs,
            service,
        });
    }

    // Named volumes (excluding explicit and Postgres auto-excluded)
    let mut included_volumes: BTreeMap<String, String> = BTreeMap::new();
    for (vol_key, vol) in volumes {
        if !excluded_volumes.contains_key(vol_key) {
            included_volumes.insert(vol_key.clone(), vol.name.clone());
        }
    }

    // Bind-mount auto-discovery and external mount warnings
    let mut paths_set = explicit_paths;
    let mut included_path_norms = explicit_path_norms.clone();
    let mut inspect_mount = |owner: &str, spec: &str| -> Result<(), String> {
        let Some((src, _)) = spec.split_once(':') else {
            return Ok(());
        };
        if !is_path_mount(src) {
            return Ok(());
        }
        validate_spec_non_empty(&format!("{owner}.volumes"), src)?;
        let norm = normalize_path_for_match(src);
        if excluded_path_norms.contains(&norm) || norm == "%h/.config/stack/Caddyfile" {
            return Ok(());
        }
        if norm == "%h/.config/stack" {
            warnings.push(format!(
                "bind mount '{src}' ({owner}) targets %h/.config/stack — skipping auto-discovery (files/stack/* are already backed up separately; add '%h/.config/stack' to [backup].exclude_paths to suppress this warning)"
            ));
            return Ok(());
        }
        if norm.starts_with("%h/.config/stack/") {
            validate_backup_path(&format!("{owner}.volumes"), src)?;
            if included_path_norms.insert(norm.clone()) {
                paths_set.insert(norm);
            }
        } else if !explicit_path_norms.contains(&norm) {
            warnings.push(format!(
                "external bind mount '{src}' ({owner}) is not under %h/.config/stack/ — add it to [backup].paths or [backup].exclude_paths"
            ));
        }
        Ok(())
    };

    for (svc_key, svc) in services {
        let owner = format!("[services.{svc_key}]");
        for spec in &svc.volumes {
            inspect_mount(&owner, spec)?;
        }
    }
    if let Some(c) = caddy {
        for spec in &c.volumes {
            inspect_mount("[caddy]", spec)?;
        }
    }

    // Units (sorted across .network, .volume, .container)
    let mut units_set: BTreeSet<String> = BTreeSet::new();
    for key in networks.keys() {
        units_set.insert(format!("{key}.network"));
    }
    for key in volumes.keys() {
        units_set.insert(format!("{key}.volume"));
    }
    for key in services.keys() {
        units_set.insert(format!("{key}.container"));
    }
    if caddy.is_some() {
        units_set.insert("caddy.container".to_string());
    }

    let stack_files = if caddy.is_some() {
        vec!["Caddyfile".to_string()]
    } else {
        Vec::new()
    };

    Ok(Some(BackupIr {
        remote: cfg.remote.clone(),
        include_rclone_conf: cfg.include_rclone_conf,
        schedule: cfg.schedule.clone(),
        randomized_delay: cfg.randomized_delay.clone(),
        persistent: cfg.persistent,
        services: backup_services,
        caddy_image,
        volumes: included_volumes,
        excluded_volumes,
        env_files: env_files_set.into_iter().collect(),
        stack_files,
        paths: paths_set.into_iter().collect(),
        units: units_set.into_iter().collect(),
        images,
        databases,
        healthchecks,
        notes,
        warnings,
    }))
}

fn render_backup_spec(b: &BackupIr) -> String {
    let mut out = String::new();
    out.push_str("schema\t1\n");
    out.push_str(&format!("remote\t{}\n", b.remote));
    out.push_str(&format!("include_rclone_conf\t{}\n", b.include_rclone_conf));
    out.push_str(&format!("schedule\t{}\n", b.schedule));
    out.push_str(&format!("randomized_delay\t{}\n", b.randomized_delay));
    out.push_str(&format!("persistent\t{}\n", b.persistent));

    for (svc_key, svc) in &b.services {
        out.push_str(&format!(
            "service\t{}\t{}\t{}\n",
            svc_key, svc.container_name, svc.image
        ));
    }
    if let Some(caddy_image) = &b.caddy_image {
        out.push_str(&format!("caddy_image\t{caddy_image}\n"));
    }
    for (vol_key, vol_name) in &b.volumes {
        out.push_str(&format!("volume\t{vol_key}\t{vol_name}\n"));
    }
    for (vol_key, reason) in &b.excluded_volumes {
        out.push_str(&format!("exclude_volume\t{vol_key}\t{reason}\n"));
    }
    for ef in &b.env_files {
        out.push_str(&format!("env_file\t{ef}\n"));
    }
    for sf in &b.stack_files {
        out.push_str(&format!("stack_file\t{sf}\n"));
    }
    for path in &b.paths {
        out.push_str(&format!("path\t{path}\n"));
    }
    for unit in &b.units {
        out.push_str(&format!("unit\t{unit}\n"));
    }
    for (img_key, img) in &b.images {
        let archive = img.archive.as_deref().unwrap_or("-");
        out.push_str(&format!(
            "image_local\t{}\t{}\t{}\t{}\t{}\n",
            img_key,
            img.service,
            img.image,
            img.strategy.as_str(),
            archive
        ));
    }
    for (db_id, db) in &b.databases {
        match db {
            BackupDatabaseIr::Postgres {
                container_name,
                user,
                database,
                password_env,
                ready_timeout_secs,
            } => {
                out.push_str(&format!(
                    "db_postgres\t{db_id}\t{container_name}\t{user}\t{database}\t{password_env}\t{ready_timeout_secs}\n"
                ));
            }
            BackupDatabaseIr::Command {
                container_name,
                ready_timeout_secs,
                dump_cmd,
                restore_cmd,
                ready_cmd,
            } => {
                out.push_str(&format!(
                    "db_cmd_meta\t{db_id}\t{container_name}\t{ready_timeout_secs}\n"
                ));
                for arg in dump_cmd {
                    out.push_str(&format!("db_cmd_dump\t{db_id}\t{arg}\n"));
                }
                for arg in restore_cmd {
                    out.push_str(&format!("db_cmd_restore\t{db_id}\t{arg}\n"));
                }
                for arg in ready_cmd {
                    out.push_str(&format!("db_cmd_ready\t{db_id}\t{arg}\n"));
                }
            }
        }
    }
    for hc in &b.healthchecks {
        let service = hc.service.as_deref().unwrap_or("-");
        out.push_str(&format!(
            "healthcheck\t{}\t{}\t{}\t{}\t{}\n",
            hc.url, hc.insecure, hc.expect_status, hc.timeout_secs, service
        ));
    }

    with_header(out)
}

fn render_backup_service() -> String {
    with_header(
        "\
[Unit]
Description=Makeshack encrypted offsite backup
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=%h/.local/bin/stack-backup.sh
"
        .to_string(),
    )
}

fn render_backup_timer(b: &BackupIr) -> String {
    with_header(format!(
        "\
[Unit]
Description=Makeshack encrypted offsite backup timer

[Timer]
OnCalendar={}
Persistent={}
RandomizedDelaySec={}

[Install]
WantedBy=timers.target
",
        b.schedule, b.persistent, b.randomized_delay
    ))
}

pub fn render_backup_files(stack: &StackIr) -> Vec<BackupRenderedFile> {
    let Some(b) = &stack.backup else {
        return Vec::new();
    };
    vec![
        BackupRenderedFile {
            kind: BackupTargetKind::Stack,
            filename: "backup.spec".to_string(),
            content: render_backup_spec(b),
        },
        BackupRenderedFile {
            kind: BackupTargetKind::SystemdUser,
            filename: "stack-backup.service".to_string(),
            content: render_backup_service(),
        },
        BackupRenderedFile {
            kind: BackupTargetKind::SystemdUser,
            filename: "stack-backup.timer".to_string(),
            content: render_backup_timer(b),
        },
    ]
}

pub(crate) fn check_backup_spec(stack_dir: &Path) -> Option<String> {
    let path = stack_dir.join("backup.spec");
    let meta = match fs::symlink_metadata(&path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return None,
        Err(e) => {
            return Some(format!(
                "WARN backup.spec: unreadable ({e}) ({})",
                path.display()
            ));
        }
        Ok(m) => m,
    };

    if !meta.file_type().is_file() {
        let kind = if meta.file_type().is_symlink() {
            "symlink"
        } else if meta.file_type().is_dir() {
            "directory"
        } else {
            "non-regular file"
        };
        return Some(format!(
            "WARN backup.spec: unreadable ({kind}) ({})",
            path.display()
        ));
    }

    let raw = match fs::read_to_string(&path) {
        Ok(s) => s,
        Err(e) => {
            return Some(format!(
                "WARN backup.spec: unreadable ({e}) ({})",
                path.display()
            ));
        }
    };

    let first = raw
        .lines()
        .map(|l| l.strip_suffix('\r').unwrap_or(l))
        .find(|l| !l.is_empty() && !l.starts_with('#'));

    match first {
        Some("schema\t1") => Some(format!("OK   backup.spec: schema 1 ({})", path.display())),
        Some(other) => Some(format!(
            "WARN backup.spec: unexpected first record '{other}' (expected 'schema\\t1') ({})",
            path.display()
        )),
        None => Some(format!(
            "WARN backup.spec: empty or missing schema header ({})",
            path.display()
        )),
    }
}

/// The first three numbers of a version such as "0.2.2" or "v0.3.0-rc1".
fn parse_version(raw: &str) -> Option<[u64; 3]> {
    let core = raw
        .trim()
        .trim_start_matches('v')
        .split(['-', '+'])
        .next()?;
    let mut parts = core.split('.').map(|p| p.parse::<u64>().ok());
    let version = [parts.next()??, parts.next()??, parts.next()??];
    parts.next().is_none().then_some(version)
}

/// Compare the installed runner with this CLI. Updating the CLI does not update
/// the runner, and runners up to v0.2.1 don't know `--version`.
fn check_backup_runner_version(runner: &Path, cli_version: &str) -> String {
    let installed = Command::new(runner)
        .arg("--version")
        .output()
        .ok()
        .filter(|out| out.status.success())
        .and_then(|out| {
            String::from_utf8_lossy(&out.stdout)
                .trim()
                .strip_prefix("stack-backup.sh ")
                .map(str::to_string)
        });
    let is_older = match installed.as_deref().and_then(parse_version) {
        Some(version) => parse_version(cli_version).is_some_and(|cli| version < cli),
        None => true,
    };
    let label = installed.unwrap_or_else(|| "0.2.1 or older".to_string());
    if is_older {
        format!(
            "WARN stack-backup.sh: version {label} is older than makeshack {cli_version}, so backups miss its fixes (run setup-backup.sh again to update it) ({})",
            runner.display()
        )
    } else {
        format!(
            "OK   stack-backup.sh: version {label}, spec version 1 ({})",
            runner.display()
        )
    }
}

pub(crate) fn check_backup_runner(runner: &Path) -> String {
    let meta = match fs::symlink_metadata(runner) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return format!("WARN stack-backup.sh: missing ({})", runner.display());
        }
        Err(e) => {
            return format!(
                "WARN stack-backup.sh: unreadable ({e}) ({})",
                runner.display()
            );
        }
        Ok(m) => m,
    };

    if !meta.file_type().is_file() {
        let kind = if meta.file_type().is_symlink() {
            "symlink"
        } else if meta.file_type().is_dir() {
            "directory"
        } else {
            "non-regular file"
        };
        return format!(
            "WARN stack-backup.sh: refusing to execute {kind} ({})",
            runner.display()
        );
    }

    match Command::new(runner).arg("--spec-version").output() {
        Ok(out) if out.status.success() => {
            let ver = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if ver == "1" {
                check_backup_runner_version(runner, env!("CARGO_PKG_VERSION"))
            } else {
                format!(
                    "WARN stack-backup.sh: spec version '{ver}' (expected '1') ({})",
                    runner.display()
                )
            }
        }
        Ok(out) => {
            let code = out
                .status
                .code()
                .map(|c| c.to_string())
                .unwrap_or_else(|| "signal".to_string());
            format!(
                "WARN stack-backup.sh: --spec-version exited with {code} (expected '1') ({})",
                runner.display()
            )
        }
        Err(e) => format!(
            "WARN stack-backup.sh: failed to execute --spec-version ({e}) ({})",
            runner.display()
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::apply::{parse_stack, MANAGED_HEADER};
    use std::fs;
    use std::path::Path;

    fn assert_matches_backup_fixture(fixture_rel: &str) {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join(fixture_rel);
        let raw = fs::read_to_string(root.join("makeshack.toml"))
            .unwrap_or_else(|e| panic!("failed to read {fixture_rel}/makeshack.toml: {e}"));
        let ir = parse_stack(&raw)
            .unwrap_or_else(|e| panic!("failed to parse {fixture_rel}/makeshack.toml: {e}"));

        let files = render_backup_files(&ir);
        assert_eq!(files.len(), 3, "expected 3 backup files for {fixture_rel}");

        for file in files {
            assert!(
                file.content.starts_with(MANAGED_HEADER),
                "{} missing managed header",
                file.filename
            );
            let fixture_path = match file.kind {
                BackupTargetKind::Stack => root.join("stack").join(&file.filename),
                BackupTargetKind::SystemdUser => root.join("systemd-user").join(&file.filename),
            };
            let expected = fs::read_to_string(&fixture_path)
                .unwrap_or_else(|e| panic!("missing fixture {}: {e}", fixture_path.display()));
            assert_eq!(
                file.content,
                expected,
                "mismatch for {} in {}",
                file.filename,
                fixture_path.display()
            );
        }
    }

    #[test]
    fn matches_backup_static_site_fixture() {
        assert_matches_backup_fixture("tests/fixtures/backup_static_site");
    }

    #[test]
    fn matches_backup_app_db_fixture() {
        assert_matches_backup_fixture("tests/fixtures/backup_app_db");
    }

    #[test]
    fn matches_backup_multi_app_fixture() {
        assert_matches_backup_fixture("tests/fixtures/backup_multi_app");
    }

    #[test]
    fn backup_examples_match_fixtures() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        for (ex, fix) in [
            (
                "examples/makeshack.backup-static-site.toml",
                "tests/fixtures/backup_static_site/makeshack.toml",
            ),
            (
                "examples/makeshack.backup-app-db.toml",
                "tests/fixtures/backup_app_db/makeshack.toml",
            ),
            (
                "examples/makeshack.backup-multi-app.toml",
                "tests/fixtures/backup_multi_app/makeshack.toml",
            ),
        ] {
            let example_raw = fs::read_to_string(root.join(ex)).unwrap();
            let stripped = example_raw
                .strip_prefix("# ")
                .and_then(|rest| rest.split_once('\n').map(|(_, body)| body))
                .unwrap_or_else(|| panic!("{ex} missing leading '# ' comment line"));
            let fixture_raw = fs::read_to_string(root.join(fix)).unwrap();
            assert_eq!(stripped, fixture_raw, "{ex} drifted from {fix}");
        }
    }

    #[test]
    fn omitted_or_disabled_backup_renders_empty() {
        let omitted = parse_stack("schema_version = \"0.2.0\"\n").unwrap();
        assert!(omitted.backup.is_none());
        assert!(render_backup_files(&omitted).is_empty());

        let disabled = parse_stack(
            r#"
schema_version = "0.2.0"

[backup]
enabled = false
"#,
        )
        .unwrap();
        assert!(disabled.backup.is_none());
        assert!(render_backup_files(&disabled).is_empty());
    }

    #[test]
    fn rejects_sqlite_database_kind() {
        let raw = r#"
schema_version = "0.2.0"

[services.app]
image = "alpine"

[backup.databases.main]
kind = "sqlite"
service = "app"
"#;
        let err = parse_stack(raw).unwrap_err();
        assert!(err.contains("sqlite"), "unexpected error: {err}");
    }

    #[test]
    fn rejects_unknown_fields_in_backup_tables() {
        for (label, raw) in [
            (
                "top-level backup",
                "schema_version = \"0.2.0\"\n[backup]\nbogus = true\n",
            ),
            (
                "postgres db",
                "schema_version = \"0.2.0\"\n[services.db]\nimage = \"postgres\"\n[backup.databases.pg]\nkind = \"postgres\"\nservice = \"db\"\nuser = \"u\"\ndatabase = \"d\"\nextra = 1\n",
            ),
            (
                "command db",
                "schema_version = \"0.2.0\"\n[services.app]\nimage = \"alpine\"\n[backup.databases.c]\nkind = \"command\"\nservice = \"app\"\ndump_cmd = [\"true\"]\nrestore_cmd = [\"true\"]\nextra = 1\n",
            ),
            (
                "image entry",
                "schema_version = \"0.2.0\"\n[services.app]\nimage = \"localhost/app:1\"\n[backup.images.app]\nservice = \"app\"\nstrategy = \"skip\"\nextra = 1\n",
            ),
            (
                "healthcheck entry",
                "schema_version = \"0.2.0\"\n[[backup.healthchecks]]\nurl = \"https://example.com\"\nextra = 1\n",
            ),
        ] {
            let err = parse_stack(raw).unwrap_err();
            assert!(
                err.contains("unknown field"),
                "expected unknown field error for {label}, got: {err}"
            );
        }
    }

    #[test]
    fn postgres_missing_user_or_database_mentions_env_files_policy() {
        let missing_user = r#"
schema_version = "0.2.0"

[services.db]
image = "docker.io/library/postgres:17-alpine"
env = { POSTGRES_DB = "app_prod" }
env_files = ["%h/.config/stack/db.env"]

[backup.databases.main]
kind = "postgres"
service = "db"
"#;
        let err = parse_stack(missing_user).unwrap_err();
        assert!(
            err.contains("env_files are intentionally not inspected — set 'user' directly under [backup.databases.main] or inline in [services.db].env"),
            "unexpected error: {err}"
        );

        let missing_db = r#"
schema_version = "0.2.0"

[services.db]
image = "docker.io/library/postgres:17-alpine"
env = { POSTGRES_USER = "app" }
env_files = ["%h/.config/stack/db.env"]

[backup.databases.main]
kind = "postgres"
service = "db"
"#;
        let err = parse_stack(missing_db).unwrap_err();
        assert!(
            err.contains("env_files are intentionally not inspected — set 'database' directly under [backup.databases.main] or inline in [services.db].env"),
            "unexpected error: {err}"
        );
    }

    #[test]
    fn postgres_auto_excludes_both_pg_mount_destinations() {
        let raw = r#"
schema_version = "0.2.0"

[volumes.pgroot]
[volumes.pgdata]
[volumes.other]

[services.db1]
image = "docker.io/library/postgres:17-alpine"
volumes = ["pgroot:/var/lib/postgresql", "other:/other"]

[services.db2]
image = "docker.io/library/postgres:17-alpine"
volumes = ["pgdata:/var/lib/postgresql/data"]

[backup.databases.one]
kind = "postgres"
service = "db1"
user = "u"
database = "d"

[backup.databases.two]
kind = "postgres"
service = "db2"
user = "u"
database = "d"
"#;
        let ir = parse_stack(raw).unwrap();
        let b = ir.backup.as_ref().unwrap();
        assert_eq!(
            b.excluded_volumes.get("pgroot").map(String::as_str),
            Some("database:one")
        );
        assert_eq!(
            b.excluded_volumes.get("pgdata").map(String::as_str),
            Some("database:two")
        );
        assert!(b.volumes.contains_key("other"));
        assert!(!b.volumes.contains_key("pgroot"));
        assert!(!b.volumes.contains_key("pgdata"));
        assert_eq!(b.notes.len(), 2);
        assert!(b.notes.iter().any(|n| n.contains("database:one")));
        assert!(b.notes.iter().any(|n| n.contains("database:two")));
    }

    #[test]
    fn warns_on_external_bind_mounts_and_uncovered_localhost_images() {
        let raw = r#"
schema_version = "0.2.0"

[services.app]
image = "localhost/app:dev"
volumes = [
  "/srv/untracked:/data",
  "/srv/covered:/covered",
  "/srv/ignored:/ignored",
  "%h/.config/stack/app-cfg:/cfg:ro",
  "%h/.config/stack/Caddyfile:/etc/caddy/Caddyfile:ro",
]

[backup]
paths = ["/srv/covered"]
exclude_paths = ["/srv/ignored"]
"#;
        let ir = parse_stack(raw).unwrap();
        let b = ir.backup.as_ref().unwrap();

        assert_eq!(
            b.paths,
            vec![
                "%h/.config/stack/app-cfg".to_string(),
                "/srv/covered".to_string()
            ]
        );
        assert_eq!(b.warnings.len(), 2, "unexpected warnings: {:?}", b.warnings);
        assert!(b
            .warnings
            .iter()
            .any(|w| w.contains("/srv/untracked") && !w.contains("/srv/covered")));
        assert!(b
            .warnings
            .iter()
            .any(|w| w.contains("localhost/app:dev") && w.contains("app")));
    }

    #[test]
    fn rejects_tabs_newlines_and_control_chars_in_spec_fields() {
        for (label, raw) in [
            (
                "tab in schedule",
                "schema_version = \"0.2.0\"\n[backup]\nschedule = \"03:00\\tbad\"\n",
            ),
            (
                "percent in schedule",
                "schema_version = \"0.2.0\"\n[backup]\nschedule = \"100%\"\n",
            ),
            (
                "tab in randomized_delay",
                "schema_version = \"0.2.0\"\n[backup]\nrandomized_delay = \"5m\\tbad\"\n",
            ),
            (
                "percent in randomized_delay",
                "schema_version = \"0.2.0\"\n[backup]\nrandomized_delay = \"5%\"\n",
            ),
            (
                "newline in path",
                "schema_version = \"0.2.0\"\n[backup]\npaths = [\"/srv/a\\nb\"]\n",
            ),
            (
                "tab in dump_cmd",
                "schema_version = \"0.2.0\"\n[services.app]\nimage = \"alpine\"\n[backup.databases.c]\nkind = \"command\"\nservice = \"app\"\ndump_cmd = [\"cmd\\targ\"]\nrestore_cmd = [\"true\"]\n",
            ),
            (
                "nul in restore_cmd",
                "schema_version = \"0.2.0\"\n[services.app]\nimage = \"alpine\"\n[backup.databases.c]\nkind = \"command\"\nservice = \"app\"\ndump_cmd = [\"true\"]\nrestore_cmd = [\"cmd\\u0000arg\"]\n",
            ),
            (
                "tab in healthcheck url",
                "schema_version = \"0.2.0\"\n[[backup.healthchecks]]\nurl = \"https://example.com/\\ta\"\n",
            ),
            (
                "whitespace in healthcheck url",
                "schema_version = \"0.2.0\"\n[[backup.healthchecks]]\nurl = \"https://example.com/a b\"\n",
            ),
            (
                "tab in env_file",
                "schema_version = \"0.2.0\"\n[services.app]\nimage = \"alpine\"\nenv_files = [\"%h/.config/stack/a\\tb.env\"]\n[backup]\n",
            ),
            (
                "dotdot in path",
                "schema_version = \"0.2.0\"\n[backup]\npaths = [\"%h/../etc/passwd\"]\n",
            ),
            (
                "relative path",
                "schema_version = \"0.2.0\"\n[backup]\npaths = [\"relative/path\"]\n",
            ),
            (
                "invalid remote",
                "schema_version = \"0.2.0\"\n[backup]\nremote = \"bad/remote\"\n",
            ),
            (
                "invalid password_env",
                "schema_version = \"0.2.0\"\n[services.db]\nimage = \"postgres\"\n[backup.databases.pg]\nkind = \"postgres\"\nservice = \"db\"\nuser = \"u\"\ndatabase = \"d\"\npassword_env = \"1BAD\"\n",
            ),
            (
                "invalid expect_status",
                "schema_version = \"0.2.0\"\n[[backup.healthchecks]]\nurl = \"https://example.com\"\nexpect_status = 99\n",
            ),
        ] {
            assert!(
                parse_stack(raw).is_err(),
                "expected {label} to be rejected"
            );
        }
    }

    #[test]
    fn sentinel_dash_rejected_in_optional_columns_allowed_in_db_cmd_argv() {
        let dash_hc_service = r#"
schema_version = "0.2.0"

[[backup.healthchecks]]
url = "https://example.com"
service = "-"
"#;
        let err = parse_stack(dash_hc_service).unwrap_err();
        assert!(err.contains("sentinel"), "unexpected error: {err}");

        let dash_archive = r#"
schema_version = "0.2.0"

[services.app]
image = "localhost/app:1"

[backup.images.app]
service = "app"
strategy = "file"
archive = "-"
"#;
        let err = parse_stack(dash_archive).unwrap_err();
        assert!(err.contains("sentinel"), "unexpected error: {err}");

        let dash_in_argv = r#"
schema_version = "0.2.0"

[services.db]
image = "docker.io/library/postgres:17-alpine"

[backup.databases.custom]
kind = "command"
service = "db"
dump_cmd = ["pg_dump", "-f", "-"]
restore_cmd = ["psql", "-f", "-"]
ready_cmd = ["sh", "-c", "test -n ok"]
"#;
        let ir = parse_stack(dash_in_argv).expect("literal '-' in db_cmd argv must be allowed");
        let spec = render_backup_files(&ir)
            .into_iter()
            .find(|f| f.filename == "backup.spec")
            .unwrap();
        assert!(spec.content.contains("db_cmd_dump\tcustom\t-\n"));
        assert!(spec.content.contains("db_cmd_restore\tcustom\t-\n"));
    }

    #[test]
    fn shipped_runner_is_not_older_than_the_cli() {
        let script = concat!(env!("CARGO_MANIFEST_DIR"), "/scripts/stack-backup.sh");
        let line = check_backup_runner(Path::new(script));
        assert!(
            line.starts_with("OK   stack-backup.sh: version "),
            "got: {line}"
        );
    }

    #[test]
    fn warns_on_database_images_without_a_database_entry() {
        let warnings = |service: &str, backup: &str| {
            let toml = format!(
                "schema_version = \"0.2.0\"\n[volumes.data]\n[services.db]\n{service}\n[backup]\n{backup}\n"
            );
            parse_stack(&toml).unwrap().backup.unwrap().warnings
        };
        let named = "volumes = [\"data:/data\"]";
        for (image, kind, hint) in [
            ("docker.io/library/mysql:8", "MySQL", "command"),
            ("mariadb", "MariaDB", "command"),
            (
                "localhost:5000/team/mongo:7@sha256:abc",
                "MongoDB",
                "command",
            ),
            ("docker.io/library/redis:7-alpine", "Redis", "command"),
            ("docker.io/valkey/valkey:8", "Valkey", "command"),
            ("docker.io/postgis/postgis:17-3.5", "Postgres", "postgres"),
        ] {
            let found = warnings(&format!("image = \"{image}\"\n{named}"), "");
            assert_eq!(found.len(), 1, "{image}: {found:?}");
            assert!(
                found[0].contains(&format!("service 'db' runs {kind} without"))
                    && found[0].contains(&format!("kind = \"{hint}\"")),
                "{image}: {found:?}"
            );
        }

        let redis = "image = \"docker.io/library/redis:7\"\n";
        let command = "[backup.databases.x]\nkind = \"command\"\nservice = \"db\"\ndump_cmd = [\"a\"]\nrestore_cmd = [\"b\"]";
        let bind = "volumes = [\"%h/.config/stack/redis:/data\"]";
        assert_eq!(warnings(&format!("{redis}{bind}"), "").len(), 1);
        for (service, backup) in [
            (format!("{redis}{named}"), command),
            (format!("{redis}{named}"), "exclude_volumes = [\"data\"]"),
            (
                format!("{redis}{bind}"),
                "exclude_paths = [\"%h/.config/stack/redis/\"]",
            ),
            (redis.to_string(), ""),
            (
                format!("{redis}volumes = [\"%h/.config/stack/redis.conf:/redis.conf:ro,Z\"]"),
                "",
            ),
            (
                format!("image = \"docker.io/prom/mysqld-exporter:1\"\n{named}"),
                "",
            ),
        ] {
            let found = warnings(&service, backup);
            assert!(found.is_empty(), "{service} {backup}: {found:?}");
        }
    }

    #[test]
    fn validates_image_strategy_and_archive_combinations() {
        let missing_both = r#"
schema_version = "0.2.0"
[services.app]
image = "localhost/app:1"
[backup.images.app]
service = "app"
"#;
        assert!(parse_stack(missing_both).is_err());

        let file_without_archive = r#"
schema_version = "0.2.0"
[services.app]
image = "localhost/app:1"
[backup.images.app]
service = "app"
strategy = "file"
"#;
        assert!(parse_stack(file_without_archive).is_err());

        let save_with_archive = r#"
schema_version = "0.2.0"
[services.app]
image = "localhost/app:1"
[backup.images.app]
service = "app"
strategy = "save"
archive = "%h/.config/stack/app.tar"
"#;
        assert!(parse_stack(save_with_archive).is_err());

        let skip_with_archive = r#"
schema_version = "0.2.0"
[services.app]
image = "localhost/app:1"
[backup.images.app]
service = "app"
strategy = "skip"
archive = "%h/.config/stack/app.tar"
"#;
        assert!(parse_stack(skip_with_archive).is_err());
    }

    fn temp_backup_test_dir(label: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "makeshack-backup-{label}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn check_backup_spec_reports_ok_or_warn_only() {
        let dir = temp_backup_test_dir("spec-probe");
        assert!(check_backup_spec(&dir).is_none());

        let spec = dir.join("backup.spec");
        fs::write(
            &spec,
            "# managed-by: makeshack\n# comment\n\nschema\t1\nremote\tbackups\n",
        )
        .unwrap();
        let ok = check_backup_spec(&dir).unwrap();
        assert!(ok.starts_with("OK   backup.spec: schema 1"), "got: {ok}");

        fs::write(&spec, "# managed-by: makeshack\n\n").unwrap();
        let empty = check_backup_spec(&dir).unwrap();
        assert!(empty.starts_with("WARN backup.spec: empty"), "got: {empty}");

        fs::write(&spec, "schema\t2\n").unwrap();
        let wrong = check_backup_spec(&dir).unwrap();
        assert!(
            wrong.starts_with("WARN backup.spec: unexpected first record"),
            "got: {wrong}"
        );

        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            let real_target = dir.join("real.spec");
            fs::write(&real_target, "schema\t1\n").unwrap();
            fs::remove_file(&spec).unwrap();
            symlink(&real_target, &spec).unwrap();
            let linked = check_backup_spec(&dir).unwrap();
            assert!(
                linked.starts_with("WARN backup.spec: unreadable (symlink)"),
                "got: {linked}"
            );

            fs::remove_file(&spec).unwrap();
            symlink(dir.join("missing"), &spec).unwrap();
            let unreadable = check_backup_spec(&dir).unwrap();
            assert!(
                unreadable.starts_with("WARN backup.spec: unreadable (symlink)"),
                "got: {unreadable}"
            );
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn rejects_duplicate_image_policy_for_same_service() {
        let raw = r#"
schema_version = "0.2.0"

[services.api]
image = "localhost/api:1"

[backup.images.one]
service = "api"
strategy = "save"

[backup.images.two]
service = "api"
strategy = "skip"
"#;
        let err = parse_stack(raw).unwrap_err();
        assert!(
            err.contains("duplicate image policy") && err.contains("api"),
            "unexpected error: {err}"
        );
    }

    #[test]
    fn tightens_postgres_ids_and_validates_env_files_and_auto_discovered_paths() {
        for (label, raw) in [
            (
                "explicit user with @",
                "schema_version = \"0.2.0\"\n[services.db]\nimage = \"postgres\"\n[backup.databases.pg]\nkind = \"postgres\"\nservice = \"db\"\nuser = \"app@tenant\"\ndatabase = \"appdb\"\n",
            ),
            (
                "explicit database with space",
                "schema_version = \"0.2.0\"\n[services.db]\nimage = \"postgres\"\n[backup.databases.pg]\nkind = \"postgres\"\nservice = \"db\"\nuser = \"app\"\ndatabase = \"app db\"\n",
            ),
            (
                "inline env user with leading dash",
                "schema_version = \"0.2.0\"\n[services.db]\nimage = \"postgres\"\nenv = { POSTGRES_USER = \"-bad\", POSTGRES_DB = \"appdb\" }\n[backup.databases.pg]\nkind = \"postgres\"\nservice = \"db\"\n",
            ),
            (
                "inline env database with dotdot",
                "schema_version = \"0.2.0\"\n[services.db]\nimage = \"postgres\"\nenv = { POSTGRES_USER = \"app\", POSTGRES_DB = \"a..b\" }\n[backup.databases.pg]\nkind = \"postgres\"\nservice = \"db\"\n",
            ),
            (
                "relative env_file",
                "schema_version = \"0.2.0\"\n[services.app]\nimage = \"alpine\"\nenv_files = [\"db.env\"]\n[backup]\n",
            ),
            (
                "dotdot env_file",
                "schema_version = \"0.2.0\"\n[services.app]\nimage = \"alpine\"\nenv_files = [\"%h/.config/stack/../db.env\"]\n[backup]\n",
            ),
            (
                "dotdot auto-discovered bind mount",
                "schema_version = \"0.2.0\"\n[services.app]\nimage = \"alpine\"\nvolumes = [\"%h/.config/stack/../other:/other\"]\n[backup]\n",
            ),
        ] {
            assert!(
                parse_stack(raw).is_err(),
                "expected {label} to be rejected"
            );
        }
    }

    #[test]
    fn deduplicates_normalized_paths() {
        let raw = r#"
schema_version = "0.2.0"

[services.app]
image = "alpine"
volumes = [
  "%h/.config/stack/site/:/srv/static:ro",
  "%h/.config/stack//site:/srv/static2:ro",
  "%h/.config/stack/./site/.:/srv/static3:ro",
  "%h/.config/stack//extra:/srv/extra:ro",
  "%h/.config/stack/./extra/:/srv/extra2:ro",
]

[backup]
paths = ["%h/.config/stack/site", "%h/.config/stack/site/", "%h/.config/stack//site", "%h/.config/stack/./site"]
"#;
        let ir = parse_stack(raw).unwrap();
        let b = ir.backup.as_ref().unwrap();
        assert_eq!(
            b.paths,
            vec![
                "%h/.config/stack/extra".to_string(),
                "%h/.config/stack/site".to_string(),
            ]
        );
    }

    #[test]
    fn rejects_stack_root_and_ancestors_in_backup_paths() {
        for bad_path in [
            "%h/.config/stack",
            "%h/.config/stack/",
            "%h/.config/stack//",
            "%h/.config/stack/.",
            "%h/.config/stack/./",
            "%h/./.config/stack",
            "%h/./.config/./stack/.",
            "%h/.config",
            "%h/.config/",
            "%h/.config/.",
            "%h/.",
            "%h/./",
            "%h//",
            "/",
            "//",
            "/.",
            "/./",
        ] {
            let raw = format!(
                r#"
schema_version = "0.2.0"

[backup]
include_rclone_conf = true
paths = ["{bad_path}"]
"#
            );
            let err = parse_stack(&raw).unwrap_err();
            assert!(
                err.contains("[backup].paths"),
                "expected [backup].paths error for {bad_path}, got: {err}"
            );
        }
    }

    #[test]
    fn warns_on_stack_root_and_ancestor_mounts_without_failing() {
        let raw = r#"
schema_version = "0.2.0"

[services.app]
image = "alpine"
volumes = [
  "%h/.config/stack:/stack:ro",
  "%h/.config/stack/:/stack2:ro",
  "%h/.config/stack/.:/stack3:ro",
  "%h/./.config/stack:/stack4:ro",
  "%h/.config:/cfg:ro",
  "%h/.config/stack//Caddyfile:/etc/caddy/Caddyfile:ro",
]

[backup]
"#;
        let ir = parse_stack(raw).unwrap();
        let b = ir.backup.as_ref().unwrap();
        assert!(
            b.paths.is_empty(),
            "stack root, ancestor, and Caddyfile must not be auto-discovered: {:?}",
            b.paths
        );
        assert_eq!(b.warnings.len(), 5, "unexpected warnings: {:?}", b.warnings);
        assert!(
            b.warnings
                .iter()
                .filter(|w| w.contains("skipping auto-discovery") && w.contains("%h/.config/stack"))
                .count()
                == 4
        );
        assert!(b
            .warnings
            .iter()
            .any(|w| w.contains("external bind mount '%h/.config'")));

        let suppressed = r#"
schema_version = "0.2.0"

[services.app]
image = "alpine"
volumes = [
  "%h/.config/stack:/stack:ro",
  "%h/.config/stack/:/stack2:ro",
  "%h/.config/stack/.:/stack3:ro",
  "%h/./.config/stack:/stack4:ro",
  "%h/.config:/cfg:ro",
]

[backup]
exclude_paths = ["%h/.config/stack", "%h/.config"]
"#;
        let ir_sup = parse_stack(suppressed).unwrap();
        let b_sup = ir_sup.backup.as_ref().unwrap();
        assert!(b_sup.paths.is_empty());
        assert!(
            b_sup.warnings.is_empty(),
            "expected exclude_paths to suppress warnings, got: {:?}",
            b_sup.warnings
        );
    }

    #[test]
    fn rejects_backslash_in_backup_paths() {
        for (label, raw) in [
            (
                "paths",
                "schema_version = \"0.2.0\"\n[backup]\npaths = [\"%h/.config/stack/a\\\\b\"]\n",
            ),
            (
                "exclude_paths",
                "schema_version = \"0.2.0\"\n[backup]\nexclude_paths = [\"/srv/a\\\\b\"]\n",
            ),
            (
                "env_files",
                "schema_version = \"0.2.0\"\n[services.app]\nimage = \"alpine\"\nenv_files = [\"%h/.config/stack/a\\\\b.env\"]\n[backup]\n",
            ),
            (
                "image archive",
                "schema_version = \"0.2.0\"\n[services.app]\nimage = \"localhost/app:1\"\n[backup.images.app]\nservice = \"app\"\nstrategy = \"file\"\narchive = \"%h/.config/stack/a\\\\b.tar\"\n",
            ),
            (
                "auto-discovered bind mount",
                "schema_version = \"0.2.0\"\n[services.app]\nimage = \"alpine\"\nvolumes = [\"%h/.config/stack/a\\\\b:/data\"]\n[backup]\n",
            ),
        ] {
            let err = parse_stack(raw).unwrap_err();
            assert!(
                err.contains('\\'),
                "expected backslash rejection error for {label}, got: {err}"
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn check_backup_runner_reports_ok_or_warn_only() {
        use std::os::unix::fs::PermissionsExt;

        let dir = temp_backup_test_dir("runner-probe");
        let runner = dir.join("stack-backup.sh");

        let missing = check_backup_runner(&runner);
        assert!(
            missing.starts_with("WARN stack-backup.sh: missing"),
            "got: {missing}"
        );

        let write_script = |body: &str| {
            fs::write(&runner, body).unwrap();
            fs::set_permissions(&runner, fs::Permissions::from_mode(0o755)).unwrap();
            // A process that a parallel test is starting can still have the script
            // open for writing. Until that ends, running it fails with ETXTBSY (26).
            for _ in 0..500 {
                match Command::new(&runner).output() {
                    Err(e) if e.raw_os_error() == Some(26) => {
                        std::thread::sleep(std::time::Duration::from_millis(10));
                    }
                    _ => break,
                }
            }
        };

        // A runner up to v0.2.1 knows --spec-version, but not --version
        write_script("#!/bin/sh\n[ \"$1\" = --spec-version ] || exit 1\necho 1\n");
        let old = check_backup_runner(&runner);
        assert!(
            old.starts_with("WARN stack-backup.sh: version 0.2.1 or older is older than makeshack"),
            "got: {old}"
        );
        assert!(old.contains("run setup-backup.sh again"), "got: {old}");

        write_script("#!/bin/sh\necho 'stack-backup.sh 0.9.10'\n");
        for (cli, expected) in [
            (
                "0.9.9",
                "OK   stack-backup.sh: version 0.9.10, spec version 1",
            ),
            (
                "0.9.10",
                "OK   stack-backup.sh: version 0.9.10, spec version 1",
            ),
            ("0.9.10-rc1", "OK   stack-backup.sh: version 0.9.10"),
            (
                "0.10.0",
                "WARN stack-backup.sh: version 0.9.10 is older than makeshack 0.10.0",
            ),
        ] {
            let line = check_backup_runner_version(&runner, cli);
            assert!(line.starts_with(expected), "got: {line}");
        }

        write_script("#!/bin/sh\necho 2\n");
        let mismatch = check_backup_runner(&runner);
        assert!(
            mismatch.starts_with("WARN stack-backup.sh: spec version '2'"),
            "got: {mismatch}"
        );

        write_script("#!/bin/sh\nexit 1\n");
        let nonzero = check_backup_runner(&runner);
        assert!(
            nonzero.starts_with("WARN stack-backup.sh: --spec-version exited with 1"),
            "got: {nonzero}"
        );

        fs::set_permissions(&runner, fs::Permissions::from_mode(0o644)).unwrap();
        let non_exec = check_backup_runner(&runner);
        assert!(
            non_exec.starts_with("WARN stack-backup.sh: failed to execute"),
            "got: {non_exec}"
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn check_backup_runner_rejects_symlink_without_executing() {
        use std::os::unix::fs::{symlink, PermissionsExt};

        let dir = temp_backup_test_dir("runner-symlink");
        let marker = dir.join("executed");
        let real_runner = dir.join("real-stack-backup.sh");
        fs::write(
            &real_runner,
            format!("#!/bin/sh\ntouch '{}'\necho 1\n", marker.display()),
        )
        .unwrap();
        fs::set_permissions(&real_runner, fs::Permissions::from_mode(0o755)).unwrap();

        let runner = dir.join("stack-backup.sh");
        symlink(&real_runner, &runner).unwrap();

        let linked = check_backup_runner(&runner);
        assert!(
            linked.starts_with("WARN stack-backup.sh: refusing to execute symlink"),
            "got: {linked}"
        );
        assert!(
            !marker.exists(),
            "symlinked stack-backup.sh must never be executed"
        );

        let _ = fs::remove_dir_all(&dir);
    }
}
