use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

pub const MANAGED_HEADER: &str = "# managed-by: makeshack\n";

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LegacyStackConfig {
    #[serde(default)]
    pub schema_version: Option<String>,
    pub network: String,
    pub postgres: PostgresConfig,
    pub app: AppConfig,
    pub caddy: LegacyCaddyConfig,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LegacyCaddyConfig {
    pub image: String,
    pub host: String,
    pub publish_port: String,
    pub tls: Option<String>,
    #[serde(default)]
    pub disable_redirects: bool,
    pub volume: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GeneralizedStackConfig {
    #[serde(default)]
    pub schema_version: Option<String>,
    #[serde(default)]
    pub networks: BTreeMap<String, NetworkConfig>,
    #[serde(default)]
    pub volumes: BTreeMap<String, VolumeConfig>,
    #[serde(default)]
    pub services: BTreeMap<String, ServiceConfig>,
    pub caddy: Option<CaddyConfig>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PostgresConfig {
    pub image: String,
    pub user: String,
    pub database: String,
    pub volume: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AppConfig {
    pub name: String,
    pub description: String,
    pub image: String,
    pub port: u16,
    pub volume: String,
    pub mount_path: String,
}

#[derive(Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NetworkConfig {
    pub name: Option<String>,
    pub driver: Option<String>,
    #[serde(default)]
    pub internal: bool,
}

#[derive(Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct VolumeConfig {
    pub name: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(untagged)]
pub enum DependencySpec {
    Simple(String),
    Detailed {
        service: String,
        #[serde(default = "default_true")]
        required: bool,
    },
}

fn default_true() -> bool {
    true
}

impl DependencySpec {
    fn service(&self) -> &str {
        match self {
            DependencySpec::Simple(s) => s,
            DependencySpec::Detailed { service, .. } => service,
        }
    }

    fn required(&self) -> bool {
        match self {
            DependencySpec::Simple(_) => true,
            DependencySpec::Detailed { required, .. } => *required,
        }
    }
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HealthcheckConfig {
    pub cmd: String,
    pub interval: Option<String>,
    pub retries: Option<u32>,
    pub start_period: Option<String>,
    pub timeout: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ServiceConfig {
    pub image: String,
    pub container_name: Option<String>,
    pub description: Option<String>,
    pub network: Option<String>,
    #[serde(default)]
    pub networks: Vec<String>,
    #[serde(default)]
    pub ports: Vec<String>,
    #[serde(default)]
    pub volumes: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default)]
    pub env_files: Vec<String>,
    #[serde(default)]
    pub depends_on: Vec<DependencySpec>,
    pub healthcheck: Option<HealthcheckConfig>,
    pub restart: Option<String>,
    pub restart_sec: Option<u32>,
    pub exec: Option<String>,
    pub user: Option<String>,
    pub user_ns: Option<String>,
    #[serde(default)]
    pub devices: Vec<String>,
    pub podman_args: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CaddyRouteConfig {
    pub host: String,
    pub tls: Option<String>,
    pub path: Option<String>,
    pub upstream: Option<String>,
    pub root: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CaddyConfig {
    pub image: String,
    #[serde(default)]
    pub networks: Vec<String>,
    #[serde(default)]
    pub ports: Vec<String>,
    #[serde(default)]
    pub volumes: Vec<String>,
    #[serde(default)]
    pub after: Vec<String>,
    #[serde(default)]
    pub routes: Vec<CaddyRouteConfig>,
    #[serde(default)]
    pub disable_redirects: bool,
    pub volume: Option<String>,
}

#[derive(Debug, Clone)]
struct NetworkIr {
    name: String,
    driver: Option<String>,
    internal: bool,
}

#[derive(Debug, Clone)]
struct VolumeIr {
    name: String,
}

#[derive(Debug, Clone)]
struct DependencyIr {
    service: String,
    required: bool,
}

#[derive(Debug, Clone)]
struct HealthcheckIr {
    cmd: String,
    interval: Option<String>,
    retries: Option<u32>,
    start_period: Option<String>,
    timeout: Option<String>,
}

#[derive(Debug, Clone)]
struct ServiceIr {
    description: String,
    image: String,
    container_name: String,
    network_mode: Option<String>,
    networks: Vec<String>,
    ports: Vec<String>,
    volumes: Vec<String>,
    env: Vec<(String, String)>,
    env_files: Vec<String>,
    depends_on: Vec<DependencyIr>,
    healthcheck: Option<HealthcheckIr>,
    restart: String,
    restart_sec: Option<u32>,
    exec: Option<String>,
    user: Option<String>,
    user_ns: Option<String>,
    devices: Vec<String>,
    podman_args: Option<String>,
}

#[derive(Debug, Clone)]
struct CaddyRouteIr {
    host: String,
    tls: Option<String>,
    path: Option<String>,
    upstream: Option<String>,
    root: Option<String>,
}

#[derive(Debug, Clone)]
struct CaddyIr {
    image: String,
    networks: Vec<String>,
    ports: Vec<String>,
    volume: Option<String>,
    volumes: Vec<String>,
    after: Vec<String>,
    disable_redirects: bool,
    routes: Vec<CaddyRouteIr>,
}

#[derive(Debug, Clone)]
pub struct StackIr {
    networks: BTreeMap<String, NetworkIr>,
    volumes: BTreeMap<String, VolumeIr>,
    services: BTreeMap<String, ServiceIr>,
    caddy: Option<CaddyIr>,
}

impl StackIr {
    pub fn container_names(&self) -> Vec<String> {
        let mut names: Vec<String> = self
            .services
            .values()
            .map(|s| s.container_name.clone())
            .collect();
        if self.caddy.is_some() {
            names.push("caddy".to_string());
        }
        names
    }
}

fn validate_single_line(field: &str, value: &str) -> Result<(), String> {
    if value.contains(['\n', '\r', '\0']) {
        return Err(format!("{field}: must not contain newlines or NUL bytes"));
    }
    Ok(())
}

fn validate_ir(ir: &StackIr) -> Result<(), String> {
    for (key, net) in &ir.networks {
        validate_single_line(&format!("[networks.{key}]"), key)?;
        validate_single_line(&format!("[networks.{key}].name"), &net.name)?;
        if let Some(driver) = &net.driver {
            validate_single_line(&format!("[networks.{key}].driver"), driver)?;
        }
    }

    for (key, vol) in &ir.volumes {
        validate_single_line(&format!("[volumes.{key}]"), key)?;
        validate_single_line(&format!("[volumes.{key}].name"), &vol.name)?;
    }

    let mut seen_container_names: BTreeMap<&str, &str> = BTreeMap::new();
    for (key, svc) in &ir.services {
        let prefix = format!("[services.{key}]");
        validate_single_line(&prefix, key)?;
        validate_single_line(&format!("{prefix}.description"), &svc.description)?;
        validate_single_line(&format!("{prefix}.image"), &svc.image)?;
        validate_single_line(&format!("{prefix}.container_name"), &svc.container_name)?;

        if ir.caddy.is_some() && svc.container_name == "caddy" {
            return Err(format!(
                "{prefix}: container_name 'caddy' conflicts with top-level [caddy]"
            ));
        }
        if let Some(prev) = seen_container_names.insert(svc.container_name.as_str(), key.as_str()) {
            return Err(format!(
                "{prefix}: duplicate container_name '{}' (already used by [services.{prev}])",
                svc.container_name
            ));
        }

        if let Some(mode) = &svc.network_mode {
            validate_single_line(&format!("{prefix}.network"), mode)?;
        }
        for net in &svc.networks {
            validate_single_line(&format!("{prefix}.networks"), net)?;
        }
        for port in &svc.ports {
            validate_single_line(&format!("{prefix}.ports"), port)?;
        }
        for vol in &svc.volumes {
            validate_single_line(&format!("{prefix}.volumes"), vol)?;
        }
        for (k, v) in &svc.env {
            validate_single_line(&format!("{prefix}.env key"), k)?;
            if k.contains('=') {
                return Err(format!("{prefix}.env key '{k}': must not contain '='"));
            }
            validate_single_line(&format!("{prefix}.env.{k}"), v)?;
        }
        for ef in &svc.env_files {
            validate_single_line(&format!("{prefix}.env_files"), ef)?;
        }
        validate_single_line(&format!("{prefix}.restart"), &svc.restart)?;
        if let Some(exec) = &svc.exec {
            validate_single_line(&format!("{prefix}.exec"), exec)?;
        }
        if let Some(user) = &svc.user {
            validate_single_line(&format!("{prefix}.user"), user)?;
        }
        if let Some(user_ns) = &svc.user_ns {
            validate_single_line(&format!("{prefix}.user_ns"), user_ns)?;
        }
        for dev in &svc.devices {
            validate_single_line(&format!("{prefix}.devices"), dev)?;
        }
        if let Some(args) = &svc.podman_args {
            validate_single_line(&format!("{prefix}.podman_args"), args)?;
        }
        if let Some(hc) = &svc.healthcheck {
            validate_single_line(&format!("{prefix}.healthcheck.cmd"), &hc.cmd)?;
            if let Some(interval) = &hc.interval {
                validate_single_line(&format!("{prefix}.healthcheck.interval"), interval)?;
            }
            if let Some(start_period) = &hc.start_period {
                validate_single_line(&format!("{prefix}.healthcheck.start_period"), start_period)?;
            }
            if let Some(timeout) = &hc.timeout {
                validate_single_line(&format!("{prefix}.healthcheck.timeout"), timeout)?;
            }
        }
    }

    if let Some(c) = &ir.caddy {
        validate_single_line("[caddy].image", &c.image)?;
        for net in &c.networks {
            validate_single_line("[caddy].networks", net)?;
        }
        for port in &c.ports {
            validate_single_line("[caddy].ports", port)?;
        }
        if let Some(vol) = &c.volume {
            validate_single_line("[caddy].volume", vol)?;
        }
        for vol in &c.volumes {
            validate_single_line("[caddy].volumes", vol)?;
        }
        for svc in &c.after {
            validate_single_line("[caddy].after", svc)?;
        }
        for route in &c.routes {
            validate_single_line("[[caddy.routes]].host", &route.host)?;
            if let Some(tls) = &route.tls {
                validate_single_line("[[caddy.routes]].tls", tls)?;
            }
            if let Some(path) = &route.path {
                validate_single_line("[[caddy.routes]].path", path)?;
            }
            if let Some(upstream) = &route.upstream {
                validate_single_line("[[caddy.routes]].upstream", upstream)?;
            }
            if let Some(root) = &route.root {
                validate_single_line("[[caddy.routes]].root", root)?;
            }
        }
    }

    Ok(())
}

fn validate_schema_version(ver: Option<&str>) -> Result<(), String> {
    if let Some(v) = ver {
        if !matches!(v, "0.1" | "0.1.1" | "1") {
            return Err(format!(
                "unsupported schema_version '{v}' (expected '0.1', '0.1.1', or '1')"
            ));
        }
    }
    Ok(())
}

fn is_path_mount(src: &str) -> bool {
    src.starts_with('/') || src.starts_with('.') || src.starts_with('%')
}

fn validate_volume_spec(
    owner: &str,
    spec: &str,
    volumes: &BTreeMap<String, VolumeIr>,
) -> Result<(), String> {
    let src = spec
        .split(':')
        .next()
        .ok_or_else(|| format!("{owner}: invalid empty volume spec"))?;
    if src.is_empty() || !spec.contains(':') {
        return Err(format!(
            "{owner}: volume spec '{spec}' must be '<source>:<dest>[:opts]'"
        ));
    }
    if !is_path_mount(src) && !volumes.contains_key(src) {
        return Err(format!("{owner}: references undeclared volume '{src}'"));
    }
    Ok(())
}

fn check_dependency_cycles(services: &BTreeMap<String, ServiceIr>) -> Result<(), String> {
    #[derive(Clone, Copy, PartialEq, Eq)]
    enum State {
        Visiting,
        Visited,
    }

    fn dfs(
        node: &str,
        services: &BTreeMap<String, ServiceIr>,
        state: &mut BTreeMap<String, State>,
    ) -> Result<(), String> {
        state.insert(node.to_string(), State::Visiting);
        if let Some(svc) = services.get(node) {
            for dep in &svc.depends_on {
                match state.get(&dep.service) {
                    Some(State::Visiting) => {
                        return Err(format!(
                            "dependency cycle detected involving '{}' and '{}'",
                            node, dep.service
                        ));
                    }
                    Some(State::Visited) => {}
                    None => dfs(&dep.service, services, state)?,
                }
            }
        }
        state.insert(node.to_string(), State::Visited);
        Ok(())
    }

    let mut state = BTreeMap::new();
    for name in services.keys() {
        if !state.contains_key(name) {
            dfs(name, services, &mut state)?;
        }
    }
    Ok(())
}

fn detect_schema_keys(table: &toml::Table) -> (Vec<&'static str>, Vec<&'static str>) {
    let mut legacy_keys = Vec::new();
    if table.contains_key("network") {
        legacy_keys.push("network");
    }
    if table.contains_key("postgres") {
        legacy_keys.push("[postgres]");
    }
    if table.contains_key("app") {
        legacy_keys.push("[app]");
    }

    let mut generalized_keys = Vec::new();
    if table.contains_key("networks") {
        generalized_keys.push("[networks]");
    }
    if table.contains_key("volumes") {
        generalized_keys.push("[volumes]");
    }
    if table.contains_key("services") {
        generalized_keys.push("[services]");
    }

    if let Some(toml::Value::Table(caddy)) = table.get("caddy") {
        if caddy.contains_key("host") {
            legacy_keys.push("[caddy].host");
        }
        if caddy.contains_key("publish_port") {
            legacy_keys.push("[caddy].publish_port");
        }
        if caddy.contains_key("tls") {
            legacy_keys.push("[caddy].tls");
        }
        if caddy.contains_key("networks") {
            generalized_keys.push("[caddy].networks");
        }
        if caddy.contains_key("ports") {
            generalized_keys.push("[caddy].ports");
        }
        if caddy.contains_key("volumes") {
            generalized_keys.push("[caddy].volumes");
        }
        if caddy.contains_key("after") {
            generalized_keys.push("[caddy].after");
        }
        if caddy.contains_key("routes") {
            generalized_keys.push("[caddy].routes");
        }
    }

    (legacy_keys, generalized_keys)
}

pub fn parse_stack(raw: &str) -> Result<StackIr, String> {
    let table: toml::Table = toml::from_str(raw).map_err(|e| format!("{e}"))?;
    let (legacy_keys, generalized_keys) = detect_schema_keys(&table);

    if !legacy_keys.is_empty() && !generalized_keys.is_empty() {
        return Err(format!(
            "cannot mix legacy schema keys ({}) with generalized schema keys ({})",
            legacy_keys.join(", "),
            generalized_keys.join(", ")
        ));
    }

    let ir = if !legacy_keys.is_empty() {
        // Re-parse original source so toml preserves exact line/column/field errors.
        let cfg: LegacyStackConfig = toml::from_str(raw).map_err(|e| format!("{e}"))?;
        lower_legacy(&cfg)?
    } else {
        let cfg: GeneralizedStackConfig = toml::from_str(raw).map_err(|e| format!("{e}"))?;
        lower_generalized(&cfg)?
    };
    validate_ir(&ir)?;
    Ok(ir)
}

fn lower_legacy(cfg: &LegacyStackConfig) -> Result<StackIr, String> {
    validate_schema_version(cfg.schema_version.as_deref())?;

    let net = &cfg.network;
    let pg = &cfg.postgres;
    let app = &cfg.app;
    let caddy = &cfg.caddy;

    let mut networks = BTreeMap::new();
    networks.insert(
        net.clone(),
        NetworkIr {
            name: net.clone(),
            driver: None,
            internal: false,
        },
    );

    let mut volumes = BTreeMap::new();
    for vol in [&pg.volume, &app.volume, &caddy.volume] {
        volumes.insert(vol.clone(), VolumeIr { name: vol.clone() });
    }

    let mut services = BTreeMap::new();
    services.insert(
        "postgres".to_string(),
        ServiceIr {
            description: "Makeshack PostgreSQL".to_string(),
            image: pg.image.clone(),
            container_name: "postgres".to_string(),
            network_mode: None,
            networks: vec![net.clone()],
            ports: vec![],
            volumes: vec![format!("{}:/var/lib/postgresql/data", pg.volume)],
            env: vec![
                ("POSTGRES_USER".to_string(), pg.user.clone()),
                ("POSTGRES_DB".to_string(), pg.database.clone()),
            ],
            env_files: vec!["%h/.config/stack/postgres.env".to_string()],
            depends_on: vec![],
            healthcheck: Some(HealthcheckIr {
                cmd: format!("pg_isready -U {} -d {}", pg.user, pg.database),
                interval: Some("10s".to_string()),
                retries: Some(5),
                start_period: Some("15s".to_string()),
                timeout: None,
            }),
            restart: "always".to_string(),
            restart_sec: None,
            exec: None,
            user: None,
            user_ns: None,
            devices: vec![],
            podman_args: None,
        },
    );

    services.insert(
        app.name.clone(),
        ServiceIr {
            description: app.description.clone(),
            image: app.image.clone(),
            container_name: app.name.clone(),
            network_mode: None,
            networks: vec![net.clone()],
            ports: vec![],
            volumes: vec![format!("{}:{}", app.volume, app.mount_path)],
            env: vec![
                ("RAILS_ENV".to_string(), "production".to_string()),
                ("HTTP_PORT".to_string(), app.port.to_string()),
                ("RAILS_LOG_TO_STDOUT".to_string(), "true".to_string()),
            ],
            env_files: vec![format!("%h/.config/stack/{}.env", app.name)],
            depends_on: vec![DependencyIr {
                service: "postgres".to_string(),
                required: true,
            }],
            healthcheck: None,
            restart: "always".to_string(),
            restart_sec: Some(3),
            exec: None,
            user: None,
            user_ns: None,
            devices: vec![],
            podman_args: None,
        },
    );

    let caddy_ir = CaddyIr {
        image: caddy.image.clone(),
        networks: vec![net.clone()],
        ports: vec![caddy.publish_port.clone()],
        volume: Some(caddy.volume.clone()),
        volumes: vec![],
        after: vec![app.name.clone()],
        disable_redirects: caddy.disable_redirects,
        routes: vec![CaddyRouteIr {
            host: caddy.host.clone(),
            tls: caddy.tls.clone(),
            path: None,
            upstream: Some(format!("{}:{}", app.name, app.port)),
            root: None,
        }],
    };

    Ok(StackIr {
        networks,
        volumes,
        services,
        caddy: Some(caddy_ir),
    })
}

fn lower_generalized(cfg: &GeneralizedStackConfig) -> Result<StackIr, String> {
    validate_schema_version(cfg.schema_version.as_deref())?;

    if cfg.caddy.is_some() && cfg.services.contains_key("caddy") {
        return Err(
            "cannot define [services.caddy] when top-level [caddy] is present (both target caddy.container)"
                .to_string(),
        );
    }

    let mut networks = BTreeMap::new();
    for (key, net) in &cfg.networks {
        networks.insert(
            key.clone(),
            NetworkIr {
                name: net.name.clone().unwrap_or_else(|| key.clone()),
                driver: net.driver.clone(),
                internal: net.internal,
            },
        );
    }

    let mut volumes = BTreeMap::new();
    for (key, vol) in &cfg.volumes {
        volumes.insert(
            key.clone(),
            VolumeIr {
                name: vol.name.clone().unwrap_or_else(|| key.clone()),
            },
        );
    }

    let mut services = BTreeMap::new();
    for (key, svc) in &cfg.services {
        if svc.network.is_some() && !svc.networks.is_empty() {
            return Err(format!(
                "[services.{key}]: cannot set both 'network' and 'networks'"
            ));
        }
        if let Some(net) = &svc.network {
            if net != "host" && !networks.contains_key(net) {
                return Err(format!(
                    "[services.{key}]: references undeclared network '{net}'"
                ));
            }
        }
        for net in &svc.networks {
            if !networks.contains_key(net) {
                return Err(format!(
                    "[services.{key}]: references undeclared network '{net}'"
                ));
            }
        }
        for vol_spec in &svc.volumes {
            validate_volume_spec(&format!("[services.{key}]"), vol_spec, &volumes)?;
        }

        let mut deps = Vec::with_capacity(svc.depends_on.len());
        for dep in &svc.depends_on {
            let target = dep.service();
            if target == key {
                return Err(format!("[services.{key}]: cannot depend on itself"));
            }
            if !cfg.services.contains_key(target) {
                return Err(format!(
                    "[services.{key}]: depends_on references undeclared service '{target}'"
                ));
            }
            deps.push(DependencyIr {
                service: target.to_string(),
                required: dep.required(),
            });
        }

        services.insert(
            key.clone(),
            ServiceIr {
                description: svc
                    .description
                    .clone()
                    .unwrap_or_else(|| format!("Makeshack {key}")),
                image: svc.image.clone(),
                container_name: svc.container_name.clone().unwrap_or_else(|| key.clone()),
                network_mode: svc.network.clone(),
                networks: svc.networks.clone(),
                ports: svc.ports.clone(),
                volumes: svc.volumes.clone(),
                env: svc
                    .env
                    .iter()
                    .map(|(k, v)| (k.clone(), v.clone()))
                    .collect(),
                env_files: svc.env_files.clone(),
                depends_on: deps,
                healthcheck: svc.healthcheck.as_ref().map(|h| HealthcheckIr {
                    cmd: h.cmd.clone(),
                    interval: h.interval.clone(),
                    retries: h.retries,
                    start_period: h.start_period.clone(),
                    timeout: h.timeout.clone(),
                }),
                restart: svc.restart.clone().unwrap_or_else(|| "always".to_string()),
                restart_sec: svc.restart_sec,
                exec: svc.exec.clone(),
                user: svc.user.clone(),
                user_ns: svc.user_ns.clone(),
                devices: svc.devices.clone(),
                podman_args: svc.podman_args.clone(),
            },
        );
    }

    check_dependency_cycles(&services)?;

    let caddy = if let Some(c) = &cfg.caddy {
        for net in &c.networks {
            if !networks.contains_key(net) {
                return Err(format!("[caddy]: references undeclared network '{net}'"));
            }
        }
        if let Some(vol) = &c.volume {
            if !volumes.contains_key(vol) {
                return Err(format!("[caddy]: references undeclared volume '{vol}'"));
            }
        }
        for vol_spec in &c.volumes {
            validate_volume_spec("[caddy]", vol_spec, &volumes)?;
        }
        for svc_name in &c.after {
            if !services.contains_key(svc_name) {
                return Err(format!(
                    "[caddy]: 'after' references undeclared service '{svc_name}'"
                ));
            }
        }

        let mut host_tls: BTreeMap<String, Option<String>> = BTreeMap::new();
        let mut routes = Vec::with_capacity(c.routes.len());
        let mut inferred_after = BTreeSet::new();

        for route in &c.routes {
            match (&route.upstream, &route.root) {
                (Some(_), Some(_)) => {
                    return Err(format!(
                        "[[caddy.routes]] for '{}': cannot set both 'upstream' and 'root'",
                        route.host
                    ));
                }
                (None, None) => {
                    return Err(format!(
                        "[[caddy.routes]] for '{}': must set either 'upstream' or 'root'",
                        route.host
                    ));
                }
                _ => {}
            }

            if let Some(existing_tls) = host_tls.get(&route.host) {
                if existing_tls != &route.tls {
                    return Err(format!(
                        "[[caddy.routes]]: conflicting tls values for host '{}'",
                        route.host
                    ));
                }
            } else {
                host_tls.insert(route.host.clone(), route.tls.clone());
            }

            if let Some(upstream) = &route.upstream {
                if let Some(svc_name) = upstream.split(':').next() {
                    if services.contains_key(svc_name) {
                        inferred_after.insert(svc_name.to_string());
                    }
                }
            }

            routes.push(CaddyRouteIr {
                host: route.host.clone(),
                tls: route.tls.clone(),
                path: route.path.clone(),
                upstream: route.upstream.clone(),
                root: route.root.clone(),
            });
        }

        let after = if !c.after.is_empty() {
            c.after.clone()
        } else {
            inferred_after.into_iter().collect()
        };

        Some(CaddyIr {
            image: c.image.clone(),
            networks: c.networks.clone(),
            ports: c.ports.clone(),
            volume: c.volume.clone(),
            volumes: c.volumes.clone(),
            after,
            disable_redirects: c.disable_redirects,
            routes,
        })
    } else {
        None
    };

    Ok(StackIr {
        networks,
        volumes,
        services,
        caddy,
    })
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

fn format_volume_mount(spec: &str) -> String {
    if let Some((src, rest)) = spec.split_once(':') {
        if is_path_mount(src) {
            spec.to_string()
        } else {
            format!("{src}.volume:{rest}")
        }
    } else {
        spec.to_string()
    }
}

fn render_volume(vol: &VolumeIr) -> String {
    with_header(format!("[Volume]\nVolumeName={}\n", vol.name))
}

fn render_network(net: &NetworkIr) -> String {
    let mut out = format!("[Network]\nNetworkName={}\n", net.name);
    if let Some(driver) = &net.driver {
        out.push_str(&format!("Driver={driver}\n"));
    }
    if net.internal {
        out.push_str("Internal=true\n");
    }
    with_header(out)
}

fn render_service(svc: &ServiceIr) -> String {
    let mut out = String::new();
    out.push_str(&format!("[Unit]\nDescription={}\n", svc.description));
    for dep in &svc.depends_on {
        out.push_str(&format!("After={}.service\n", dep.service));
        if dep.required {
            out.push_str(&format!("Requires={}.service\n", dep.service));
        }
    }

    out.push_str(&format!(
        "\n[Container]\nImage={}\nContainerName={}\n",
        svc.image, svc.container_name
    ));
    if let Some(mode) = &svc.network_mode {
        if mode == "host" {
            out.push_str("Network=host\n");
        } else {
            out.push_str(&format!("Network={mode}.network\n"));
        }
    }
    for net in &svc.networks {
        out.push_str(&format!("Network={net}.network\n"));
    }
    for port in &svc.ports {
        out.push_str(&format!("PublishPort={port}\n"));
    }
    for vol in &svc.volumes {
        out.push_str(&format!("Volume={}\n", format_volume_mount(vol)));
    }
    for (k, v) in &svc.env {
        out.push_str(&format!("Environment={k}={v}\n"));
    }
    for ef in &svc.env_files {
        out.push_str(&format!("EnvironmentFile={ef}\n"));
    }
    if let Some(exec) = &svc.exec {
        out.push_str(&format!("Exec={exec}\n"));
    }
    if let Some(user) = &svc.user {
        out.push_str(&format!("User={user}\n"));
    }
    if let Some(user_ns) = &svc.user_ns {
        out.push_str(&format!("UserNS={user_ns}\n"));
    }
    for dev in &svc.devices {
        out.push_str(&format!("AddDevice={dev}\n"));
    }
    if let Some(args) = &svc.podman_args {
        out.push_str(&format!("PodmanArgs={args}\n"));
    }
    if let Some(hc) = &svc.healthcheck {
        out.push_str(&format!("HealthCmd={}\n", hc.cmd));
        if let Some(interval) = &hc.interval {
            out.push_str(&format!("HealthInterval={interval}\n"));
        }
        if let Some(retries) = hc.retries {
            out.push_str(&format!("HealthRetries={retries}\n"));
        }
        if let Some(start_period) = &hc.start_period {
            out.push_str(&format!("HealthStartPeriod={start_period}\n"));
        }
        if let Some(timeout) = &hc.timeout {
            out.push_str(&format!("HealthTimeout={timeout}\n"));
        }
    }

    out.push_str(&format!("\n[Service]\nRestart={}\n", svc.restart));
    if let Some(sec) = svc.restart_sec {
        out.push_str(&format!("RestartSec={sec}\n"));
    }
    out.push_str("\n[Install]\nWantedBy=default.target\n");

    with_header(out)
}

fn render_caddy_unit(c: &CaddyIr) -> String {
    let mut out = String::from("[Unit]\nDescription=Makeshack Caddy\n");
    for svc in &c.after {
        out.push_str(&format!("After={svc}.service\n"));
    }

    out.push_str(&format!(
        "\n[Container]\nImage={}\nContainerName=caddy\n",
        c.image
    ));
    for net in &c.networks {
        out.push_str(&format!("Network={net}.network\n"));
    }
    for port in &c.ports {
        out.push_str(&format!("PublishPort={port}\n"));
    }
    out.push_str("Volume=%h/.config/stack/Caddyfile:/etc/caddy/Caddyfile:ro\n");
    if let Some(vol) = &c.volume {
        out.push_str(&format!("Volume={vol}.volume:/data\n"));
    }
    for vol in &c.volumes {
        out.push_str(&format!("Volume={}\n", format_volume_mount(vol)));
    }

    out.push_str("\n[Service]\nRestart=always\n\n[Install]\nWantedBy=default.target\n");
    with_header(out)
}

fn render_caddyfile(c: &CaddyIr) -> String {
    let mut out = String::from("{\n\tadmin off\n");
    if c.disable_redirects {
        out.push_str("\tauto_https disable_redirects\n");
    }
    out.push_str("}\n");

    let mut sites: BTreeMap<&str, (Option<&str>, Vec<&CaddyRouteIr>)> = BTreeMap::new();
    for route in &c.routes {
        sites
            .entry(route.host.as_str())
            .and_modify(|(_, routes)| routes.push(route))
            .or_insert_with(|| (route.tls.as_deref(), vec![route]));
    }

    for (host, (tls, routes)) in sites {
        out.push_str(&format!("\n{host} {{\n"));
        if let Some(tls_val) = tls {
            out.push_str(&format!("\ttls {tls_val}\n"));
        }
        for route in routes {
            if let Some(path) = &route.path {
                out.push_str(&format!("\thandle {path} {{\n"));
                if let Some(upstream) = &route.upstream {
                    out.push_str(&format!("\t\treverse_proxy {upstream}\n"));
                } else if let Some(root) = &route.root {
                    out.push_str(&format!("\t\troot * {root}\n\t\tfile_server\n"));
                }
                out.push_str("\t}\n");
            } else if let Some(upstream) = &route.upstream {
                out.push_str(&format!("\treverse_proxy {upstream}\n"));
            } else if let Some(root) = &route.root {
                out.push_str(&format!("\troot * {root}\n\tfile_server\n"));
            }
        }
        out.push_str("}\n");
    }

    with_header(out)
}

pub fn render_all(stack: &StackIr) -> Vec<RenderedFile> {
    let mut files = Vec::new();

    for (key, net) in &stack.networks {
        files.push(RenderedFile {
            kind: TargetKind::Systemd,
            filename: format!("{key}.network"),
            content: render_network(net),
        });
    }
    for (key, vol) in &stack.volumes {
        files.push(RenderedFile {
            kind: TargetKind::Systemd,
            filename: format!("{key}.volume"),
            content: render_volume(vol),
        });
    }
    for (key, svc) in &stack.services {
        files.push(RenderedFile {
            kind: TargetKind::Systemd,
            filename: format!("{key}.container"),
            content: render_service(svc),
        });
    }
    if let Some(caddy) = &stack.caddy {
        files.push(RenderedFile {
            kind: TargetKind::Systemd,
            filename: "caddy.container".to_string(),
            content: render_caddy_unit(caddy),
        });
        files.push(RenderedFile {
            kind: TargetKind::Stack,
            filename: "Caddyfile".to_string(),
            content: render_caddyfile(caddy),
        });
    }

    files
}

pub(crate) fn write_atomic(dest: &Path, content: &[u8]) -> Result<(), String> {
    let parent = dest
        .parent()
        .ok_or_else(|| format!("invalid destination path {}", dest.display()))?;
    let name = dest
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(|| format!("invalid destination filename {}", dest.display()))?;
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_path = parent.join(format!(
        ".{name}.makeshack-tmp.{}.{nanos}",
        std::process::id()
    ));

    if let Err(e) = fs::write(&tmp_path, content) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("failed to write {}: {e}", dest.display()));
    }
    if let Err(e) = fs::rename(&tmp_path, dest) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("failed to replace {}: {e}", dest.display()));
    }
    Ok(())
}

pub fn find_stale_managed_units(
    systemd_dir: &Path,
    rendered: &[RenderedFile],
) -> Result<Vec<PathBuf>, String> {
    if !systemd_dir.exists() {
        return Ok(Vec::new());
    }

    let expected: BTreeSet<&str> = rendered
        .iter()
        .filter(|f| f.kind == TargetKind::Systemd)
        .map(|f| f.filename.as_str())
        .collect();

    let mut stale = Vec::new();
    let entries = fs::read_dir(systemd_dir)
        .map_err(|e| format!("failed to read {}: {e}", systemd_dir.display()))?;
    for entry in entries {
        let entry =
            entry.map_err(|e| format!("failed to read entry in {}: {e}", systemd_dir.display()))?;
        if !entry.file_type().map(|t| t.is_file()).unwrap_or(false) {
            continue;
        }
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if expected.contains(name) {
            continue;
        }
        if let Ok(content) = fs::read_to_string(&path) {
            if content.starts_with(MANAGED_HEADER) {
                stale.push(path);
            }
        }
    }

    stale.sort();
    Ok(stale)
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
    let ir =
        parse_stack(&raw).map_err(|e| format!("failed to parse {}: {e}", config_path.display()))?;

    let files = render_all(&ir);

    // Pre-flight check: refuse to overwrite unmanaged files or symlinks unless --force
    for file in &files {
        let dir = match file.kind {
            TargetKind::Systemd => systemd_dir,
            TargetKind::Stack => stack_dir,
        };
        let dest = dir.join(&file.filename);
        match fs::symlink_metadata(&dest) {
            Ok(meta) => {
                if meta.is_dir() {
                    return Err(format!(
                        "refusing to overwrite directory {}",
                        dest.display()
                    ));
                }
                if meta.file_type().is_symlink() {
                    if !force {
                        return Err(format!(
                            "refusing to overwrite unmanaged symlink {} (pass --force to replace it)",
                            dest.display()
                        ));
                    }
                    continue;
                }
                let existing = fs::read(&dest)
                    .map_err(|e| format!("failed to read existing {}: {e}", dest.display()))?;
                if !existing.starts_with(MANAGED_HEADER.as_bytes()) && !force {
                    return Err(format!(
                        "refusing to overwrite unmanaged file {} (pass --force to adopt it)",
                        dest.display()
                    ));
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(format!("failed to inspect {}: {e}", dest.display())),
        }
    }

    // Warn (never auto-delete) on stale managed units in systemd_dir.
    for stale in find_stale_managed_units(systemd_dir, &files)? {
        println!("WARN stale managed unit (not deleted): {}", stale.display());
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
        let is_regular = fs::symlink_metadata(&dest)
            .map(|m| m.is_file())
            .unwrap_or(false);
        let unchanged =
            is_regular && fs::read_to_string(&dest).ok().as_deref() == Some(file.content.as_str());

        if unchanged {
            println!("UNCHANGED {}", dest.display());
            continue;
        }

        if dry_run {
            println!("WOULD WRITE {}", dest.display());
        } else {
            write_atomic(&dest, file.content.as_bytes())?;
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

    fn assert_matches_fixture_dir(toml_rel: &str, fixture_rel: &str, expected_count: usize) {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let raw = fs::read_to_string(root.join(toml_rel))
            .unwrap_or_else(|e| panic!("failed to read {toml_rel}: {e}"));
        let ir = parse_stack(&raw).unwrap_or_else(|e| panic!("failed to parse {toml_rel}: {e}"));

        let rendered = render_all(&ir);
        assert_eq!(rendered.len(), expected_count);

        for file in rendered {
            assert!(
                file.content.starts_with(MANAGED_HEADER),
                "{} missing managed header",
                file.filename
            );
            let body = file.content.strip_prefix(MANAGED_HEADER).unwrap();

            let fixture_path = match file.kind {
                TargetKind::Systemd => root.join(fixture_rel).join("systemd").join(&file.filename),
                TargetKind::Stack => root.join(fixture_rel).join("stack").join(&file.filename),
            };
            let expected = fs::read_to_string(&fixture_path)
                .unwrap_or_else(|e| panic!("missing fixture {}: {e}", fixture_path.display()));

            assert_eq!(
                body,
                expected,
                "mismatch for {} against {}",
                file.filename,
                fixture_path.display()
            );
        }
    }

    #[test]
    fn matches_demo_fixtures_byte_for_byte() {
        assert_matches_fixture_dir("makeshack.toml", "tests/fixtures/demo", 8);
    }

    #[test]
    fn matches_generalized_fixtures_byte_for_byte() {
        assert_matches_fixture_dir(
            "tests/fixtures/generalized/makeshack.toml",
            "tests/fixtures/generalized",
            7,
        );
    }

    #[test]
    fn matches_static_site_fixtures_byte_for_byte() {
        assert_matches_fixture_dir(
            "tests/fixtures/static_site/makeshack.toml",
            "tests/fixtures/static_site",
            4,
        );
    }

    #[test]
    fn rejects_mixed_legacy_and_generalized_keys() {
        let raw = r#"
network = "makeshack"

[networks.appnet]
"#;
        let err = parse_stack(raw).unwrap_err();
        assert!(err.contains("network"), "unexpected error: {err}");
        assert!(err.contains("[networks]"), "unexpected error: {err}");

        let raw_caddy = r#"
[networks.appnet]

[caddy]
image = "docker.io/library/caddy:2-alpine"
host = "localhost:8443"
ports = ["8443:8443"]
"#;
        let err_caddy = parse_stack(raw_caddy).unwrap_err();
        assert!(
            err_caddy.contains("[caddy].host"),
            "unexpected error: {err_caddy}"
        );
        assert!(
            err_caddy.contains("[caddy].ports"),
            "unexpected error: {err_caddy}"
        );
    }

    #[test]
    fn preserves_toml_line_and_field_errors() {
        let raw = r#"
[services.api]
image = 123
"#;
        let err = parse_stack(raw).unwrap_err();
        assert!(
            err.contains("line 3"),
            "expected line number in error: {err}"
        );
        assert!(err.contains("image"), "expected field name in error: {err}");
    }

    #[test]
    fn rejects_services_caddy_when_top_level_caddy_present() {
        let raw = r#"
[services.caddy]
image = "docker.io/library/caddy:2-alpine"

[caddy]
image = "docker.io/library/caddy:2-alpine"
"#;
        let err = parse_stack(raw).unwrap_err();
        assert!(err.contains("[services.caddy]"), "unexpected error: {err}");
    }

    #[test]
    fn rejects_conflicting_tls_on_shared_host() {
        let raw = r#"
[caddy]
image = "docker.io/library/caddy:2-alpine"

[[caddy.routes]]
host = "example.com"
tls = "internal"
path = "/a/*"
upstream = "a:80"

[[caddy.routes]]
host = "example.com"
path = "/b/*"
upstream = "b:80"
"#;
        let err = parse_stack(raw).unwrap_err();
        assert!(err.contains("conflicting tls"), "unexpected error: {err}");
    }

    #[test]
    fn rejects_dependency_cycles_and_undeclared_refs() {
        let cycle_raw = r#"
[services.a]
image = "alpine"
depends_on = ["b"]

[services.b]
image = "alpine"
depends_on = ["a"]
"#;
        let cycle_err = parse_stack(cycle_raw).unwrap_err();
        assert!(cycle_err.contains("cycle"), "unexpected error: {cycle_err}");

        let missing_vol_raw = r#"
[services.app]
image = "alpine"
volumes = ["missing:/data"]
"#;
        let vol_err = parse_stack(missing_vol_raw).unwrap_err();
        assert!(
            vol_err.contains("undeclared volume"),
            "unexpected error: {vol_err}"
        );
    }

    #[test]
    fn detects_stale_managed_units_without_deleting() {
        let base =
            std::env::temp_dir().join(format!("makeshack-stale-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let systemd_dir = base.join("systemd");
        let stack_dir = base.join("stack");
        fs::create_dir_all(&systemd_dir).unwrap();

        let stale_managed = systemd_dir.join("old-worker.container");
        let unmanaged = systemd_dir.join("custom.container");
        fs::write(
            &stale_managed,
            format!("{MANAGED_HEADER}[Container]\nImage=alpine\n"),
        )
        .unwrap();
        fs::write(&unmanaged, "[Container]\nImage=alpine\n").unwrap();

        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let config_path = root.join("makeshack.toml");
        run_apply(&config_path, &systemd_dir, &stack_dir, true, false, false).unwrap();

        let raw = fs::read_to_string(&config_path).unwrap();
        let ir = parse_stack(&raw).unwrap();
        let rendered = render_all(&ir);
        let stale = find_stale_managed_units(&systemd_dir, &rendered).unwrap();

        assert_eq!(stale, vec![stale_managed.clone()]);
        assert!(
            stale_managed.exists(),
            "stale unit must never be auto-deleted"
        );
        assert!(unmanaged.exists(), "unmanaged unit must be untouched");

        let _ = fs::remove_dir_all(&base);
    }

    fn temp_test_dir(label: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "makeshack-apply-{label}-{}-{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        dir
    }

    #[test]
    fn rejects_container_name_collisions_and_newlines() {
        let dup_raw = r#"
[services.a]
image = "alpine"
container_name = "shared"

[services.b]
image = "alpine"
container_name = "shared"
"#;
        let dup_err = parse_stack(dup_raw).unwrap_err();
        assert!(dup_err.contains("duplicate container_name"), "{dup_err}");

        let caddy_collision_raw = r#"
[services.proxy_helper]
image = "alpine"
container_name = "caddy"

[caddy]
image = "docker.io/library/caddy:2-alpine"
"#;
        let caddy_err = parse_stack(caddy_collision_raw).unwrap_err();
        assert!(caddy_err.contains("caddy"), "{caddy_err}");

        let newline_raw = r#"
[services.api]
image = "alpine"
env = { OK = "line1\nEnvironment=INJECTED=1" }
"#;
        let nl_err = parse_stack(newline_raw).unwrap_err();
        assert!(nl_err.contains("newlines"), "{nl_err}");

        let eq_key_raw = r#"
[services.api]
image = "alpine"
env = { "BAD=KEY" = "val" }
"#;
        let eq_err = parse_stack(eq_key_raw).unwrap_err();
        assert!(eq_err.contains("'='"), "{eq_err}");
    }

    #[test]
    fn dry_run_force_and_idempotency_work_without_temp_leftovers() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let config_path = root.join("makeshack.toml");
        let base = temp_test_dir("safety");
        let systemd_dir = base.join("systemd");
        let stack_dir = base.join("stack");

        // --dry-run creates no directories or files
        run_apply(&config_path, &systemd_dir, &stack_dir, true, false, false).unwrap();
        assert!(!systemd_dir.exists());
        assert!(!stack_dir.exists());

        // Unmanaged file blocks apply without --force
        fs::create_dir_all(&stack_dir).unwrap();
        let caddyfile = stack_dir.join("Caddyfile");
        fs::write(&caddyfile, "localhost:80 {\n}\n").unwrap();
        let err =
            run_apply(&config_path, &systemd_dir, &stack_dir, false, false, false).unwrap_err();
        assert!(err.contains("--force"), "unexpected error: {err}");
        assert!(
            !systemd_dir.exists(),
            "pre-flight failure must not write units"
        );

        // --force adopts unmanaged file
        run_apply(&config_path, &systemd_dir, &stack_dir, false, true, false).unwrap();
        let adopted = fs::read_to_string(&caddyfile).unwrap();
        assert!(adopted.starts_with(MANAGED_HEADER));

        // Second apply is idempotent (no temp files left behind)
        run_apply(&config_path, &systemd_dir, &stack_dir, false, false, false).unwrap();
        for dir in [&systemd_dir, &stack_dir] {
            for entry in fs::read_dir(dir).unwrap() {
                let name = entry.unwrap().file_name().to_string_lossy().into_owned();
                assert!(
                    !name.contains(".makeshack-tmp."),
                    "leftover temp file in {}: {name}",
                    dir.display()
                );
            }
        }

        let _ = fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn refuses_dangling_symlink_without_force_and_replaces_with_force() {
        use std::os::unix::fs::symlink;

        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let config_path = root.join("makeshack.toml");
        let base = temp_test_dir("dangling-symlink");
        let systemd_dir = base.join("systemd");
        let stack_dir = base.join("stack");
        fs::create_dir_all(&stack_dir).unwrap();

        let dangling_target = base.join("does-not-exist");
        let caddyfile = stack_dir.join("Caddyfile");
        symlink(&dangling_target, &caddyfile).unwrap();

        let err =
            run_apply(&config_path, &systemd_dir, &stack_dir, false, false, false).unwrap_err();
        assert!(err.contains("symlink"), "unexpected error: {err}");
        assert!(!dangling_target.exists());

        run_apply(&config_path, &systemd_dir, &stack_dir, false, true, false).unwrap();
        let meta = fs::symlink_metadata(&caddyfile).unwrap();
        assert!(
            meta.is_file(),
            "forced apply should replace symlink with file"
        );
        assert!(!meta.file_type().is_symlink());
        assert!(!dangling_target.exists(), "must not write through symlink");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn examples_match_fixtures_byte_for_byte() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        for (ex, fix) in [
            (
                "examples/makeshack.generalized.toml",
                "tests/fixtures/generalized/makeshack.toml",
            ),
            (
                "examples/makeshack.static-site.toml",
                "tests/fixtures/static_site/makeshack.toml",
            ),
        ] {
            let a = fs::read_to_string(root.join(ex)).unwrap();
            let b = fs::read_to_string(root.join(fix)).unwrap();
            assert_eq!(a, b, "{ex} drifted from {fix}");
        }
    }
}
