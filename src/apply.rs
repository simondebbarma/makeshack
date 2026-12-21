use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;
use std::process::Command;

pub const MANAGED_HEADER: &str = "# managed-by: makeshack\n";

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StackConfig {
    #[serde(default)]
    pub schema_version: Option<String>,
    // Legacy v0.1 fields
    pub network: Option<String>,
    pub postgres: Option<PostgresConfig>,
    pub app: Option<AppConfig>,
    // Generalized v0.1.1 fields
    #[serde(default)]
    pub networks: BTreeMap<String, NetworkConfig>,
    #[serde(default)]
    pub volumes: BTreeMap<String, VolumeConfig>,
    #[serde(default)]
    pub services: BTreeMap<String, ServiceConfig>,
    // Shared [caddy] section (supports legacy or generalized fields)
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
    // Legacy v0.1 fields
    pub host: Option<String>,
    pub publish_port: Option<String>,
    pub tls: Option<String>,
    // Generalized v0.1.1 fields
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
    // Common fields
    #[serde(default)]
    pub disable_redirects: bool,
    pub volume: Option<String>,
}

#[derive(Debug, Clone)]
struct ResolvedNetwork {
    name: String,
    driver: Option<String>,
    internal: bool,
}

#[derive(Debug, Clone)]
struct ResolvedVolume {
    name: String,
}

#[derive(Debug, Clone)]
struct ResolvedDependency {
    service: String,
    required: bool,
}

#[derive(Debug, Clone)]
struct ResolvedHealthcheck {
    cmd: String,
    interval: Option<String>,
    retries: Option<u32>,
    start_period: Option<String>,
    timeout: Option<String>,
}

#[derive(Debug, Clone)]
struct ResolvedService {
    description: String,
    image: String,
    container_name: String,
    network_mode: Option<String>,
    networks: Vec<String>,
    ports: Vec<String>,
    volumes: Vec<String>,
    env: Vec<(String, String)>,
    env_files: Vec<String>,
    depends_on: Vec<ResolvedDependency>,
    healthcheck: Option<ResolvedHealthcheck>,
    restart: String,
    restart_sec: Option<u32>,
    exec: Option<String>,
    user: Option<String>,
    user_ns: Option<String>,
    devices: Vec<String>,
    podman_args: Option<String>,
}

#[derive(Debug, Clone)]
struct ResolvedCaddyRoute {
    host: String,
    tls: Option<String>,
    path: Option<String>,
    upstream: Option<String>,
    root: Option<String>,
}

#[derive(Debug, Clone)]
struct ResolvedCaddy {
    image: String,
    networks: Vec<String>,
    ports: Vec<String>,
    volume: Option<String>,
    volumes: Vec<String>,
    after: Vec<String>,
    disable_redirects: bool,
    routes: Vec<ResolvedCaddyRoute>,
}

#[derive(Debug, Clone)]
pub struct ResolvedStack {
    networks: BTreeMap<String, ResolvedNetwork>,
    volumes: BTreeMap<String, ResolvedVolume>,
    services: BTreeMap<String, ResolvedService>,
    caddy: Option<ResolvedCaddy>,
}

fn is_path_mount(src: &str) -> bool {
    src.starts_with('/') || src.starts_with('.') || src.starts_with('%')
}

fn validate_volume_spec(
    owner: &str,
    spec: &str,
    volumes: &BTreeMap<String, ResolvedVolume>,
) -> Result<(), String> {
    let src = spec
        .split(':')
        .next()
        .ok_or_else(|| format!("{owner}: invalid empty volume spec"))?;
    if src.is_empty() || !spec.contains(':') {
        return Err(format!("{owner}: volume spec '{spec}' must be '<source>:<dest>[:opts]'"));
    }
    if !is_path_mount(src) && !volumes.contains_key(src) {
        return Err(format!(
            "{owner}: references undeclared volume '{src}'"
        ));
    }
    Ok(())
}

fn check_dependency_cycles(services: &BTreeMap<String, ResolvedService>) -> Result<(), String> {
    #[derive(Clone, Copy, PartialEq, Eq)]
    enum State {
        Visiting,
        Visited,
    }

    fn dfs(
        node: &str,
        services: &BTreeMap<String, ResolvedService>,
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

impl StackConfig {
    pub fn resolve(&self) -> Result<ResolvedStack, String> {
        if let Some(ver) = &self.schema_version {
            if !matches!(ver.as_str(), "0.1" | "0.1.1" | "1") {
                return Err(format!(
                    "unsupported schema_version '{ver}' (expected '0.1', '0.1.1', or '1')"
                ));
            }
        }

        let mut legacy_keys = Vec::new();
        if self.network.is_some() {
            legacy_keys.push("network");
        }
        if self.postgres.is_some() {
            legacy_keys.push("[postgres]");
        }
        if self.app.is_some() {
            legacy_keys.push("[app]");
        }
        if let Some(c) = &self.caddy {
            if c.host.is_some() {
                legacy_keys.push("[caddy].host");
            }
            if c.publish_port.is_some() {
                legacy_keys.push("[caddy].publish_port");
            }
            if c.tls.is_some() {
                legacy_keys.push("[caddy].tls");
            }
        }

        let mut generalized_keys = Vec::new();
        if !self.networks.is_empty() {
            generalized_keys.push("[networks]");
        }
        if !self.volumes.is_empty() {
            generalized_keys.push("[volumes]");
        }
        if !self.services.is_empty() {
            generalized_keys.push("[services]");
        }
        if let Some(c) = &self.caddy {
            if !c.networks.is_empty() {
                generalized_keys.push("[caddy].networks");
            }
            if !c.ports.is_empty() {
                generalized_keys.push("[caddy].ports");
            }
            if !c.volumes.is_empty() {
                generalized_keys.push("[caddy].volumes");
            }
            if !c.after.is_empty() {
                generalized_keys.push("[caddy].after");
            }
            if !c.routes.is_empty() {
                generalized_keys.push("[caddy].routes");
            }
        }

        if !legacy_keys.is_empty() && !generalized_keys.is_empty() {
            return Err(format!(
                "cannot mix legacy schema keys ({}) with generalized schema keys ({})",
                legacy_keys.join(", "),
                generalized_keys.join(", ")
            ));
        }

        if self.caddy.is_some() && self.services.contains_key("caddy") {
            return Err(
                "cannot define [services.caddy] when top-level [caddy] is present (both target caddy.container)"
                    .to_string(),
            );
        }

        if !legacy_keys.is_empty() {
            self.resolve_legacy()
        } else {
            self.resolve_generalized()
        }
    }

    fn resolve_legacy(&self) -> Result<ResolvedStack, String> {
        let net = self
            .network
            .as_ref()
            .ok_or_else(|| "legacy schema requires 'network'".to_string())?;
        let pg = self
            .postgres
            .as_ref()
            .ok_or_else(|| "legacy schema requires '[postgres]'".to_string())?;
        let app = self
            .app
            .as_ref()
            .ok_or_else(|| "legacy schema requires '[app]'".to_string())?;
        let caddy = self
            .caddy
            .as_ref()
            .ok_or_else(|| "legacy schema requires '[caddy]'".to_string())?;

        let caddy_host = caddy
            .host
            .as_ref()
            .ok_or_else(|| "legacy '[caddy]' requires 'host'".to_string())?;
        let caddy_pub_port = caddy
            .publish_port
            .as_ref()
            .ok_or_else(|| "legacy '[caddy]' requires 'publish_port'".to_string())?;
        let caddy_vol = caddy
            .volume
            .as_ref()
            .ok_or_else(|| "legacy '[caddy]' requires 'volume'".to_string())?;

        let mut networks = BTreeMap::new();
        networks.insert(
            net.clone(),
            ResolvedNetwork {
                name: net.clone(),
                driver: None,
                internal: false,
            },
        );

        let mut volumes = BTreeMap::new();
        for vol in [&pg.volume, &app.volume, caddy_vol] {
            volumes.insert(vol.clone(), ResolvedVolume { name: vol.clone() });
        }

        let mut services = BTreeMap::new();
        services.insert(
            "postgres".to_string(),
            ResolvedService {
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
                healthcheck: Some(ResolvedHealthcheck {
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
            ResolvedService {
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
                depends_on: vec![ResolvedDependency {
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

        let resolved_caddy = ResolvedCaddy {
            image: caddy.image.clone(),
            networks: vec![net.clone()],
            ports: vec![caddy_pub_port.clone()],
            volume: Some(caddy_vol.clone()),
            volumes: vec![],
            after: vec![app.name.clone()],
            disable_redirects: caddy.disable_redirects,
            routes: vec![ResolvedCaddyRoute {
                host: caddy_host.clone(),
                tls: caddy.tls.clone(),
                path: None,
                upstream: Some(format!("{}:{}", app.name, app.port)),
                root: None,
            }],
        };

        Ok(ResolvedStack {
            networks,
            volumes,
            services,
            caddy: Some(resolved_caddy),
        })
    }

    fn resolve_generalized(&self) -> Result<ResolvedStack, String> {
        let mut networks = BTreeMap::new();
        for (key, net) in &self.networks {
            networks.insert(
                key.clone(),
                ResolvedNetwork {
                    name: net.name.clone().unwrap_or_else(|| key.clone()),
                    driver: net.driver.clone(),
                    internal: net.internal,
                },
            );
        }

        let mut volumes = BTreeMap::new();
        for (key, vol) in &self.volumes {
            volumes.insert(
                key.clone(),
                ResolvedVolume {
                    name: vol.name.clone().unwrap_or_else(|| key.clone()),
                },
            );
        }

        let mut services = BTreeMap::new();
        for (key, svc) in &self.services {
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
                if !self.services.contains_key(target) {
                    return Err(format!(
                        "[services.{key}]: depends_on references undeclared service '{target}'"
                    ));
                }
                deps.push(ResolvedDependency {
                    service: target.to_string(),
                    required: dep.required(),
                });
            }

            services.insert(
                key.clone(),
                ResolvedService {
                    description: svc
                        .description
                        .clone()
                        .unwrap_or_else(|| format!("Makeshack {key}")),
                    image: svc.image.clone(),
                    container_name: svc
                        .container_name
                        .clone()
                        .unwrap_or_else(|| key.clone()),
                    network_mode: svc.network.clone(),
                    networks: svc.networks.clone(),
                    ports: svc.ports.clone(),
                    volumes: svc.volumes.clone(),
                    env: svc.env.iter().map(|(k, v)| (k.clone(), v.clone())).collect(),
                    env_files: svc.env_files.clone(),
                    depends_on: deps,
                    healthcheck: svc.healthcheck.as_ref().map(|h| ResolvedHealthcheck {
                        cmd: h.cmd.clone(),
                        interval: h.interval.clone(),
                        retries: h.retries,
                        start_period: h.start_period.clone(),
                        timeout: h.timeout.clone(),
                    }),
                    restart: svc
                        .restart
                        .clone()
                        .unwrap_or_else(|| "always".to_string()),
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

        let caddy = if let Some(c) = &self.caddy {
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

                routes.push(ResolvedCaddyRoute {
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

            Some(ResolvedCaddy {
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

        Ok(ResolvedStack {
            networks,
            volumes,
            services,
            caddy,
        })
    }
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

fn render_volume(vol: &ResolvedVolume) -> String {
    with_header(format!("[Volume]\nVolumeName={}\n", vol.name))
}

fn render_network(net: &ResolvedNetwork) -> String {
    let mut out = format!("[Network]\nNetworkName={}\n", net.name);
    if let Some(driver) = &net.driver {
        out.push_str(&format!("Driver={driver}\n"));
    }
    if net.internal {
        out.push_str("Internal=true\n");
    }
    with_header(out)
}

fn render_service(svc: &ResolvedService) -> String {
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

fn render_caddy_unit(c: &ResolvedCaddy) -> String {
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

fn render_caddyfile(c: &ResolvedCaddy) -> String {
    let mut out = String::from("{\n\tadmin off\n");
    if c.disable_redirects {
        out.push_str("\tauto_https disable_redirects\n");
    }
    out.push_str("}\n");

    let mut sites: BTreeMap<&str, (Option<&str>, Vec<&ResolvedCaddyRoute>)> = BTreeMap::new();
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

pub fn render_all(stack: &ResolvedStack) -> Vec<RenderedFile> {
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
    let resolved = cfg.resolve()?;

    let files = render_all(&resolved);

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

    fn assert_matches_fixture_dir(toml_rel: &str, fixture_rel: &str, expected_count: usize) {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let raw = fs::read_to_string(root.join(toml_rel))
            .unwrap_or_else(|e| panic!("failed to read {toml_rel}: {e}"));
        let cfg: StackConfig =
            toml::from_str(&raw).unwrap_or_else(|e| panic!("failed to parse {toml_rel}: {e}"));
        let resolved = cfg
            .resolve()
            .unwrap_or_else(|e| panic!("failed to resolve {toml_rel}: {e}"));

        let rendered = render_all(&resolved);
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
                body, expected,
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
        let cfg: StackConfig = toml::from_str(raw).unwrap();
        let err = cfg.resolve().unwrap_err();
        assert!(err.contains("network"), "unexpected error: {err}");
        assert!(err.contains("[networks]"), "unexpected error: {err}");

        let raw_caddy = r#"
[networks.appnet]

[caddy]
image = "docker.io/library/caddy:2-alpine"
host = "localhost:8443"
ports = ["8443:8443"]
"#;
        let cfg_caddy: StackConfig = toml::from_str(raw_caddy).unwrap();
        let err_caddy = cfg_caddy.resolve().unwrap_err();
        assert!(err_caddy.contains("[caddy].host"), "unexpected error: {err_caddy}");
        assert!(err_caddy.contains("[caddy].ports"), "unexpected error: {err_caddy}");
    }

    #[test]
    fn rejects_services_caddy_when_top_level_caddy_present() {
        let raw = r#"
[services.caddy]
image = "docker.io/library/caddy:2-alpine"

[caddy]
image = "docker.io/library/caddy:2-alpine"
"#;
        let cfg: StackConfig = toml::from_str(raw).unwrap();
        let err = cfg.resolve().unwrap_err();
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
        let cfg: StackConfig = toml::from_str(raw).unwrap();
        let err = cfg.resolve().unwrap_err();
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
        let cycle_cfg: StackConfig = toml::from_str(cycle_raw).unwrap();
        let cycle_err = cycle_cfg.resolve().unwrap_err();
        assert!(cycle_err.contains("cycle"), "unexpected error: {cycle_err}");

        let missing_vol_raw = r#"
[services.app]
image = "alpine"
volumes = ["missing:/data"]
"#;
        let vol_cfg: StackConfig = toml::from_str(missing_vol_raw).unwrap();
        let vol_err = vol_cfg.resolve().unwrap_err();
        assert!(vol_err.contains("undeclared volume"), "unexpected error: {vol_err}");
    }
}