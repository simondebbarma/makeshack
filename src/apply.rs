use crate::backup;
use crate::ui::Style;
use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Command;

pub const MANAGED_HEADER: &str = "# managed-by: makeshack\n";

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StackConfig {
    #[serde(default)]
    pub schema_version: Option<String>,
    #[serde(default)]
    pub networks: BTreeMap<String, NetworkConfig>,
    #[serde(default)]
    pub volumes: BTreeMap<String, VolumeConfig>,
    #[serde(default)]
    pub services: BTreeMap<String, ServiceConfig>,
    pub caddy: Option<CaddyConfig>,
    #[serde(default)]
    pub backup: Option<backup::BackupConfig>,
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
#[serde(deny_unknown_fields)]
pub struct DetailedDependency {
    pub service: String,
    #[serde(default = "default_true")]
    pub required: bool,
}

#[derive(Debug, Deserialize)]
#[serde(untagged)]
pub enum DependencySpec {
    Simple(String),
    Detailed(DetailedDependency),
}

fn default_true() -> bool {
    true
}

impl DependencySpec {
    fn service(&self) -> &str {
        match self {
            DependencySpec::Simple(s) => s,
            DependencySpec::Detailed(d) => &d.service,
        }
    }

    fn required(&self) -> bool {
        match self {
            DependencySpec::Simple(_) => true,
            DependencySpec::Detailed(d) => d.required,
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
pub(crate) struct NetworkIr {
    name: String,
    driver: Option<String>,
    internal: bool,
}

#[derive(Debug, Clone)]
pub(crate) struct VolumeIr {
    pub(crate) name: String,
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
pub(crate) struct ServiceIr {
    description: String,
    pub(crate) image: String,
    pub(crate) container_name: String,
    network_mode: Option<String>,
    networks: Vec<String>,
    ports: Vec<String>,
    pub(crate) volumes: Vec<String>,
    pub(crate) env: Vec<(String, String)>,
    pub(crate) env_files: Vec<String>,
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
pub(crate) struct CaddyIr {
    pub(crate) image: String,
    networks: Vec<String>,
    ports: Vec<String>,
    volume: Option<String>,
    pub(crate) volumes: Vec<String>,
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
    pub backup: Option<backup::BackupIr>,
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

    pub fn container_to_service_map(&self) -> BTreeMap<String, String> {
        let mut map: BTreeMap<String, String> = self
            .services
            .iter()
            .map(|(key, svc)| (svc.container_name.clone(), key.clone()))
            .collect();
        if self.caddy.is_some() {
            map.insert("caddy".to_string(), "caddy".to_string());
        }
        map
    }
}

pub fn has_managed_header(path: &Path) -> Result<bool, String> {
    let header = MANAGED_HEADER.as_bytes();
    let mut file =
        fs::File::open(path).map_err(|e| format!("failed to read {}: {e}", path.display()))?;
    let mut buf = [0u8; MANAGED_HEADER.len()];
    let mut read = 0;
    while read < header.len() {
        match file.read(&mut buf[read..]) {
            Ok(0) => return Ok(false),
            Ok(n) => read += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(format!("failed to read {}: {e}", path.display())),
        }
    }
    Ok(buf == header)
}

fn validate_single_line(field: &str, value: &str) -> Result<(), String> {
    if value.contains(['\n', '\r', '\0']) {
        return Err(format!("{field}: must not contain newlines or NUL bytes"));
    }
    Ok(())
}

fn validate_non_empty(field: &str, value: &str) -> Result<(), String> {
    validate_single_line(field, value)?;
    if value.is_empty() {
        return Err(format!("{field}: must not be empty"));
    }
    Ok(())
}

pub(crate) fn validate_unit_key(field: &str, value: &str) -> Result<(), String> {
    validate_non_empty(field, value)?;
    if value.contains("..") {
        return Err(format!("{field} '{value}': must not contain '..'"));
    }
    let mut chars = value.chars();
    let first_ok = chars.next().is_some_and(|c| c.is_ascii_alphanumeric());
    let rest_ok = chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'));
    if !first_ok || !rest_ok {
        return Err(format!(
            "{field} '{value}': must match ^[A-Za-z0-9][A-Za-z0-9._-]*$"
        ));
    }
    Ok(())
}

fn validate_caddy_token(field: &str, value: &str) -> Result<(), String> {
    validate_non_empty(field, value)?;
    if value.contains(['{', '}']) {
        return Err(format!("{field}: must not contain '{{' or '}}'"));
    }
    if value.chars().any(char::is_whitespace) {
        return Err(format!("{field}: must not contain whitespace"));
    }
    Ok(())
}

fn validate_caddy_tls(field: &str, value: &str) -> Result<(), String> {
    validate_non_empty(field, value)?;
    if value.contains(['{', '}']) {
        return Err(format!("{field}: must not contain '{{' or '}}'"));
    }
    if value.chars().any(char::is_control) {
        return Err(format!("{field}: must not contain control characters"));
    }
    Ok(())
}

fn validate_ir(ir: &StackIr) -> Result<(), String> {
    let mut seen_network_names: BTreeMap<&str, &str> = BTreeMap::new();
    for (key, net) in &ir.networks {
        validate_unit_key(&format!("[networks.{key}]"), key)?;
        validate_unit_key(&format!("[networks.{key}].name"), &net.name)?;
        if let Some(prev) = seen_network_names.insert(net.name.as_str(), key.as_str()) {
            return Err(format!(
                "[networks.{key}]: duplicate NetworkName '{}' (already used by [networks.{prev}])",
                net.name
            ));
        }
        if let Some(driver) = &net.driver {
            validate_single_line(&format!("[networks.{key}].driver"), driver)?;
        }
    }

    let mut seen_volume_names: BTreeMap<&str, &str> = BTreeMap::new();
    for (key, vol) in &ir.volumes {
        validate_unit_key(&format!("[volumes.{key}]"), key)?;
        validate_unit_key(&format!("[volumes.{key}].name"), &vol.name)?;
        if let Some(prev) = seen_volume_names.insert(vol.name.as_str(), key.as_str()) {
            return Err(format!(
                "[volumes.{key}]: duplicate VolumeName '{}' (already used by [volumes.{prev}])",
                vol.name
            ));
        }
    }

    let mut seen_container_names: BTreeMap<&str, &str> = BTreeMap::new();
    for (key, svc) in &ir.services {
        let prefix = format!("[services.{key}]");
        validate_unit_key(&prefix, key)?;
        validate_single_line(&format!("{prefix}.description"), &svc.description)?;
        validate_non_empty(&format!("{prefix}.image"), &svc.image)?;
        validate_unit_key(&format!("{prefix}.container_name"), &svc.container_name)?;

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
            validate_non_empty(&format!("{prefix}.ports"), port)?;
        }
        for vol in &svc.volumes {
            validate_single_line(&format!("{prefix}.volumes"), vol)?;
        }
        for (k, v) in &svc.env {
            validate_non_empty(&format!("{prefix}.env key"), k)?;
            if k.contains('=') {
                return Err(format!("{prefix}.env key '{k}': must not contain '='"));
            }
            validate_single_line(&format!("{prefix}.env.{k}"), v)?;
        }
        for ef in &svc.env_files {
            validate_non_empty(&format!("{prefix}.env_files"), ef)?;
        }
        validate_non_empty(&format!("{prefix}.restart"), &svc.restart)?;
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
            validate_non_empty(&format!("{prefix}.devices"), dev)?;
        }
        if let Some(args) = &svc.podman_args {
            validate_single_line(&format!("{prefix}.podman_args"), args)?;
        }
        if let Some(hc) = &svc.healthcheck {
            validate_non_empty(&format!("{prefix}.healthcheck.cmd"), &hc.cmd)?;
            if let Some(interval) = &hc.interval {
                validate_non_empty(&format!("{prefix}.healthcheck.interval"), interval)?;
            }
            if let Some(start_period) = &hc.start_period {
                validate_non_empty(&format!("{prefix}.healthcheck.start_period"), start_period)?;
            }
            if let Some(timeout) = &hc.timeout {
                validate_non_empty(&format!("{prefix}.healthcheck.timeout"), timeout)?;
            }
        }
    }

    if let Some(c) = &ir.caddy {
        validate_non_empty("[caddy].image", &c.image)?;
        for net in &c.networks {
            validate_single_line("[caddy].networks", net)?;
        }
        for port in &c.ports {
            validate_non_empty("[caddy].ports", port)?;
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
        let mut seen_host_paths: BTreeMap<&str, BTreeSet<Option<&str>>> = BTreeMap::new();
        for route in &c.routes {
            validate_caddy_token("[[caddy.routes]].host", &route.host)?;
            if let Some(tls) = &route.tls {
                validate_caddy_tls("[[caddy.routes]].tls", tls)?;
            }
            if let Some(path) = &route.path {
                validate_caddy_token("[[caddy.routes]].path", path)?;
            }
            if let Some(upstream) = &route.upstream {
                validate_caddy_token("[[caddy.routes]].upstream", upstream)?;
            }
            if let Some(root) = &route.root {
                validate_caddy_token("[[caddy.routes]].root", root)?;
            }
            let paths = seen_host_paths.entry(route.host.as_str()).or_default();
            if !paths.insert(route.path.as_deref()) {
                match &route.path {
                    Some(path) => {
                        return Err(format!(
                            "[[caddy.routes]]: duplicate path '{path}' for host '{}'",
                            route.host
                        ));
                    }
                    None => {
                        return Err(format!(
                            "[[caddy.routes]]: multiple pathless routes for host '{}'",
                            route.host
                        ));
                    }
                }
            }
        }
    }

    Ok(())
}

fn validate_schema_version(ver: Option<&str>) -> Result<(), String> {
    if let Some(v) = ver {
        if !matches!(v, "0.2.0" | "0.1.1" | "1") {
            return Err(format!(
                "unsupported schema_version '{v}' (expected '0.2.0', '0.1.1', or '1')"
            ));
        }
    }
    Ok(())
}

pub(crate) fn is_path_mount(src: &str) -> bool {
    src.starts_with('/') || src.starts_with('.') || src.starts_with('%')
}

fn validate_volume_spec(
    owner: &str,
    spec: &str,
    volumes: &BTreeMap<String, VolumeIr>,
) -> Result<(), String> {
    let (src, rest) = spec
        .split_once(':')
        .ok_or_else(|| format!("{owner}: volume spec '{spec}' must be '<source>:<dest>[:opts]'"))?;
    let dest = rest.split(':').next().unwrap_or("");
    if src.is_empty() || dest.is_empty() {
        return Err(format!(
            "{owner}: volume spec '{spec}' must be '<source>:<dest>[:opts]'"
        ));
    }
    if src.starts_with('.') {
        return Err(format!(
            "{owner}: relative volume source '{src}' is not supported; Quadlet requires absolute host paths (or %h/...) or named volumes"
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

pub fn parse_stack(raw: &str) -> Result<StackIr, String> {
    let cfg: StackConfig = toml::from_str(raw).map_err(|e| format!("{e}"))?;
    let ir = lower_stack(&cfg)?;
    validate_ir(&ir)?;
    Ok(ir)
}

fn lower_stack(cfg: &StackConfig) -> Result<StackIr, String> {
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
            if net == "host" && !svc.ports.is_empty() {
                return Err(format!(
                    "[services.{key}]: cannot combine network = \"host\" with ports"
                ));
            }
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

        let container_to_service: BTreeMap<&str, &str> = services
            .iter()
            .map(|(key, svc)| (svc.container_name.as_str(), key.as_str()))
            .collect();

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
                let target = extract_upstream_host(upstream);
                if services.contains_key(target) {
                    inferred_after.insert(target.to_string());
                } else if let Some(svc_key) = container_to_service.get(target) {
                    inferred_after.insert((*svc_key).to_string());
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

    let backup = match &cfg.backup {
        Some(b) => backup::lower_backup(b, &networks, &volumes, &services, caddy.as_ref())?,
        None => None,
    };

    Ok(StackIr {
        networks,
        volumes,
        services,
        caddy,
        backup,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TargetKind {
    Systemd,
    Stack,
    UserSystemd,
}

#[derive(Debug)]
pub struct RenderedFile {
    pub kind: TargetKind,
    pub filename: String,
    pub content: String,
    pub mode: Option<u32>,
}

pub(crate) fn with_header(body: String) -> String {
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

/// `%` and `$` as systemd needs them to pass a value on unchanged. Quadlet puts
/// these values in `ExecStart=`, where systemd replaces `$$`, `$NAME` and `${NAME}`.
fn escape_exec_value(value: &str) -> String {
    value.replace('%', "%%").replace('$', "$$")
}

// Podman waits for the image download inside the start, and systemd allows only
// 90 seconds by default.
const START_TIMEOUT: &str = "TimeoutStartSec=900\n";

fn format_systemd_env(key: &str, value: &str) -> String {
    let escaped_key = escape_exec_value(key);
    let escaped_val = escape_exec_value(value);
    let needs_quote = escaped_key
        .chars()
        .chain(escaped_val.chars())
        .any(|c| c.is_whitespace() || matches!(c, '"' | '\'' | '\\'));
    if needs_quote {
        let quoted_key = escaped_key.replace('\\', "\\\\").replace('"', "\\\"");
        let quoted_val = escaped_val.replace('\\', "\\\\").replace('"', "\\\"");
        format!("Environment=\"{quoted_key}={quoted_val}\"\n")
    } else {
        format!("Environment={escaped_key}={escaped_val}\n")
    }
}

fn render_service(svc: &ServiceIr) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "[Unit]\nDescription={}\n",
        svc.description.replace('%', "%%")
    ));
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
        out.push_str(&format_systemd_env(k, v));
    }
    for ef in &svc.env_files {
        out.push_str(&format!("EnvironmentFile={ef}\n"));
    }
    if let Some(exec) = &svc.exec {
        out.push_str(&format!("Exec={}\n", escape_exec_value(exec)));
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
        out.push_str(&format!("PodmanArgs={}\n", escape_exec_value(args)));
    }
    if let Some(hc) = &svc.healthcheck {
        out.push_str(&format!("HealthCmd={}\n", escape_exec_value(&hc.cmd)));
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
    out.push_str(START_TIMEOUT);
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

    out.push_str(&format!(
        "\n[Service]\nRestart=always\n{START_TIMEOUT}\n[Install]\nWantedBy=default.target\n"
    ));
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
        let has_path_routes = routes.iter().any(|r| r.path.is_some());
        if has_path_routes {
            let mut fallback = None;
            for route in routes {
                if let Some(path) = &route.path {
                    out.push_str(&format!("\thandle {path} {{\n"));
                    if let Some(upstream) = &route.upstream {
                        out.push_str(&format!("\t\treverse_proxy {upstream}\n"));
                    } else if let Some(root) = &route.root {
                        out.push_str(&format!("\t\troot * {root}\n\t\tfile_server\n"));
                    }
                    out.push_str("\t}\n");
                } else {
                    fallback = Some(route);
                }
            }
            if let Some(route) = fallback {
                out.push_str("\thandle {\n");
                if let Some(upstream) = &route.upstream {
                    out.push_str(&format!("\t\treverse_proxy {upstream}\n"));
                } else if let Some(root) = &route.root {
                    out.push_str(&format!("\t\troot * {root}\n\t\tfile_server\n"));
                }
                out.push_str("\t}\n");
            }
        } else {
            for route in routes {
                if let Some(upstream) = &route.upstream {
                    out.push_str(&format!("\treverse_proxy {upstream}\n"));
                } else if let Some(root) = &route.root {
                    out.push_str(&format!("\troot * {root}\n\tfile_server\n"));
                }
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
            mode: None,
        });
    }
    for (key, vol) in &stack.volumes {
        files.push(RenderedFile {
            kind: TargetKind::Systemd,
            filename: format!("{key}.volume"),
            content: render_volume(vol),
            mode: None,
        });
    }
    for (key, svc) in &stack.services {
        files.push(RenderedFile {
            kind: TargetKind::Systemd,
            filename: format!("{key}.container"),
            content: render_service(svc),
            mode: None,
        });
    }
    if let Some(caddy) = &stack.caddy {
        files.push(RenderedFile {
            kind: TargetKind::Systemd,
            filename: "caddy.container".to_string(),
            content: render_caddy_unit(caddy),
            mode: None,
        });
        files.push(RenderedFile {
            kind: TargetKind::Stack,
            filename: "Caddyfile".to_string(),
            content: render_caddyfile(caddy),
            mode: None,
        });
    }
    for bf in backup::render_backup_files(stack) {
        let (kind, mode) = match bf.kind {
            backup::BackupTargetKind::Stack => {
                let m = if bf.filename == "backup.spec" {
                    Some(0o600)
                } else {
                    None
                };
                (TargetKind::Stack, m)
            }
            backup::BackupTargetKind::SystemdUser => (TargetKind::UserSystemd, None),
        };
        files.push(RenderedFile {
            kind,
            filename: bf.filename,
            content: bf.content,
            mode,
        });
    }

    files
}

fn extract_upstream_host(upstream: &str) -> &str {
    let without_scheme = upstream
        .strip_prefix("http://")
        .or_else(|| upstream.strip_prefix("https://"))
        .or_else(|| upstream.strip_prefix("h2c://"))
        .or_else(|| upstream.strip_prefix("ws://"))
        .or_else(|| upstream.strip_prefix("wss://"))
        .unwrap_or(upstream);
    let authority = without_scheme.split('/').next().unwrap_or(without_scheme);
    if let Some(rest) = authority.strip_prefix('[') {
        if let Some((ipv6, _)) = rest.split_once(']') {
            return ipv6;
        }
    }
    authority.split(':').next().unwrap_or(authority)
}

pub(crate) fn is_temp_file_name(name: &str) -> bool {
    name.starts_with('.') && name.contains(".makeshack-tmp.")
}

pub(crate) fn write_atomic(dest: &Path, content: &[u8]) -> Result<(), String> {
    write_atomic_mode(dest, content, None)
}

pub(crate) fn write_atomic_mode(
    dest: &Path,
    content: &[u8],
    mode: Option<u32>,
) -> Result<(), String> {
    use std::io::Write;

    let parent = dest
        .parent()
        .ok_or_else(|| format!("invalid destination path {}", dest.display()))?;
    let name = dest
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(|| format!("invalid destination filename {}", dest.display()))?;
    let existing_perms = fs::symlink_metadata(dest)
        .ok()
        .filter(|m| m.is_file())
        .map(|m| m.permissions());
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_path = parent.join(format!(
        ".{name}.makeshack-tmp.{}.{nanos}",
        std::process::id()
    ));

    let write_res = (|| -> std::io::Result<()> {
        let mut opts = fs::OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        #[cfg(unix)]
        if let Some(m) = mode {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(m);
        }
        let mut file = opts.open(&tmp_path)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if let Some(m) = mode {
                file.set_permissions(fs::Permissions::from_mode(m))?;
            } else if let Some(perms) = existing_perms {
                file.set_permissions(perms)?;
            }
        }
        #[cfg(not(unix))]
        {
            let _ = mode;
            if let Some(perms) = existing_perms {
                file.set_permissions(perms)?;
            }
        }
        file.write_all(content)?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(e) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("failed to write {}: {e}", dest.display()));
    }
    if let Err(e) = fs::rename(&tmp_path, dest) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("failed to replace {}: {e}", dest.display()));
    }
    let sync_dir = if parent.as_os_str().is_empty() {
        Path::new(".")
    } else {
        parent
    };
    if let Ok(dir) = fs::File::open(sync_dir) {
        if let Err(e) = dir.sync_all() {
            if !matches!(
                e.kind(),
                std::io::ErrorKind::InvalidInput | std::io::ErrorKind::Unsupported
            ) {
                return Err(format!("failed to sync {}: {e}", sync_dir.display()));
            }
        }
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
        if expected.contains(name) || is_temp_file_name(name) {
            continue;
        }
        if has_managed_header(&path).unwrap_or(false) {
            stale.push(path);
        }
    }

    stale.sort();
    Ok(stale)
}

pub fn find_stale_managed_backup_files(
    stack_dir: &Path,
    user_systemd_dir: Option<&Path>,
    rendered: &[RenderedFile],
) -> Result<Vec<PathBuf>, String> {
    let expected_stack: BTreeSet<&str> = rendered
        .iter()
        .filter(|f| f.kind == TargetKind::Stack)
        .map(|f| f.filename.as_str())
        .collect();
    let expected_user: BTreeSet<&str> = rendered
        .iter()
        .filter(|f| f.kind == TargetKind::UserSystemd)
        .map(|f| f.filename.as_str())
        .collect();

    let mut stale = Vec::new();
    let mut check_candidate = |path: PathBuf| {
        let is_file = fs::symlink_metadata(&path)
            .map(|m| m.file_type().is_file())
            .unwrap_or(false);
        if is_file && has_managed_header(&path).unwrap_or(false) {
            stale.push(path);
        }
    };

    if !expected_stack.contains("backup.spec") && stack_dir.exists() {
        check_candidate(stack_dir.join("backup.spec"));
    }
    if let Some(user_dir) = user_systemd_dir {
        if user_dir.exists() {
            for name in ["stack-backup.service", "stack-backup.timer"] {
                if !expected_user.contains(name) {
                    check_candidate(user_dir.join(name));
                }
            }
        }
    }

    stale.sort();
    Ok(stale)
}

pub(crate) fn load_stack(config_path: &Path) -> Result<StackIr, String> {
    let raw = fs::read_to_string(config_path)
        .map_err(|e| format!("failed to read {}: {e}", config_path.display()))?;
    parse_stack(&raw).map_err(|e| format!("failed to parse {}: {e}", config_path.display()))
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct ApplyOptions<'a> {
    pub(crate) dry_run: bool,
    pub(crate) force: bool,
    pub(crate) reload: bool,
    pub(crate) backup_runner: Option<&'a Path>,
}

#[cfg(test)]
pub fn run_apply(
    config_path: &Path,
    systemd_dir: &Path,
    stack_dir: &Path,
    user_systemd_dir: Option<&Path>,
    dry_run: bool,
    force: bool,
    reload: bool,
) -> Result<(), String> {
    let ir = load_stack(config_path)?;
    apply_stack(
        &ir,
        systemd_dir,
        stack_dir,
        user_systemd_dir,
        ApplyOptions {
            dry_run,
            force,
            reload,
            backup_runner: None,
        },
    )
}

pub(crate) fn apply_stack(
    ir: &StackIr,
    systemd_dir: &Path,
    stack_dir: &Path,
    user_systemd_dir: Option<&Path>,
    opts: ApplyOptions<'_>,
) -> Result<(), String> {
    let files = render_all(ir);

    let resolve_target_dir = |kind: TargetKind, filename: &str| -> Result<&Path, String> {
        match kind {
            TargetKind::Systemd => Ok(systemd_dir),
            TargetKind::Stack => Ok(stack_dir),
            TargetKind::UserSystemd => user_systemd_dir.ok_or_else(|| {
                format!(
                    "--user-systemd-dir is required alongside explicit directories to render {filename}"
                )
            }),
        }
    };

    // Pre-flight check: refuse to overwrite unmanaged files or symlinks unless --force
    for file in &files {
        let dir = resolve_target_dir(file.kind, &file.filename)?;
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
                    if !opts.force {
                        return Err(format!(
                            "refusing to overwrite unmanaged symlink {} (pass --force to replace it)",
                            dest.display()
                        ));
                    }
                    continue;
                }
                if !meta.file_type().is_file() {
                    return Err(format!(
                        "refusing to overwrite non-regular file {}",
                        dest.display()
                    ));
                }
                if !has_managed_header(&dest)? && !opts.force {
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

    let style = Style::stdout();

    if let Some(b) = &ir.backup {
        for note in &b.notes {
            let label = if style.is_fancy() {
                style.bold(&style.cyan("AUTO-EXCLUDED"))
            } else {
                "AUTO-EXCLUDED".to_string()
            };
            let detail = note.strip_prefix("auto-excluded ").unwrap_or(note);
            println!("{label} {detail}");
        }
        for warning in &b.warnings {
            println!("{}", style.warn("backup:", warning));
        }
        if let Some(runner) = opts.backup_runner {
            let probe = backup::check_backup_runner(runner);
            if let Some(rest) = probe.strip_prefix("WARN ") {
                println!("{}", style.warn("", rest));
            }
        }
    }

    // Warn (never auto-delete) on stale managed units and backup files.
    for stale in find_stale_managed_units(systemd_dir, &files)? {
        println!(
            "{}",
            style.warn(
                "stale managed unit (not deleted):",
                &stale.display().to_string()
            )
        );
    }
    for stale in find_stale_managed_backup_files(stack_dir, user_systemd_dir, &files)? {
        println!(
            "{}",
            style.warn(
                "stale managed backup file (not deleted):",
                &stale.display().to_string()
            )
        );
    }

    let has_user_systemd = files.iter().any(|f| f.kind == TargetKind::UserSystemd);
    if !opts.dry_run {
        fs::create_dir_all(systemd_dir)
            .map_err(|e| format!("failed to create {}: {e}", systemd_dir.display()))?;
        fs::create_dir_all(stack_dir)
            .map_err(|e| format!("failed to create {}: {e}", stack_dir.display()))?;
        if has_user_systemd {
            if let Some(user_dir) = user_systemd_dir {
                fs::create_dir_all(user_dir)
                    .map_err(|e| format!("failed to create {}: {e}", user_dir.display()))?;
            }
        }
    }

    let mut app_changed = false;
    let mut app_updated_existing = false;
    let mut backup_changed = false;
    let mut written = 0usize;
    let mut unchanged_count = 0usize;
    for file in &files {
        let dir = resolve_target_dir(file.kind, &file.filename)?;
        let dest = dir.join(&file.filename);
        let meta = fs::symlink_metadata(&dest).ok();
        let is_regular = meta.as_ref().map(|m| m.is_file()).unwrap_or(false);
        let existed = meta.is_some();
        #[cfg(unix)]
        let mode_matches = match file.mode {
            Some(expected) => {
                use std::os::unix::fs::PermissionsExt;
                meta.as_ref()
                    .map(|m| m.permissions().mode() & 0o777 == expected)
                    .unwrap_or(false)
            }
            None => true,
        };
        #[cfg(not(unix))]
        let mode_matches = true;
        let unchanged = is_regular
            && mode_matches
            && fs::read_to_string(&dest).ok().as_deref() == Some(file.content.as_str());

        if unchanged {
            println!("{} {}", style.dim("UNCHANGED"), dest.display());
            unchanged_count += 1;
            continue;
        }

        if opts.dry_run {
            let label = if style.is_fancy() {
                style.bold(&style.cyan("WOULD WRITE"))
            } else {
                "WOULD WRITE".to_string()
            };
            println!("{label} {}", dest.display());
            written += 1;
        } else {
            write_atomic_mode(&dest, file.content.as_bytes(), file.mode)?;
            println!("{} {}", style.green("WROTE"), dest.display());
            written += 1;
            if matches!(file.kind, TargetKind::Systemd)
                || (file.kind == TargetKind::Stack && file.filename == "Caddyfile")
            {
                app_changed = true;
                if existed {
                    app_updated_existing = true;
                }
            }
            if matches!(file.kind, TargetKind::UserSystemd)
                || (file.kind == TargetKind::Stack && file.filename == "backup.spec")
            {
                backup_changed = true;
            }
        }
    }

    let mut reloaded = false;
    // Also when nothing changed: an earlier reload may have failed
    if !opts.dry_run && opts.reload {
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
        println!("{} systemd user daemon", style.green("RELOADED"));
        reloaded = true;
    }

    if opts.dry_run {
        println!("Dry run complete: {written} would write, {unchanged_count} unchanged.");
    } else if reloaded {
        println!(
            "Applied {written} written, {unchanged_count} unchanged (systemd daemon reloaded)."
        );
    } else {
        println!("Applied {written} written, {unchanged_count} unchanged.");
    }

    if !opts.dry_run && opts.reload {
        if backup_changed && !app_changed {
            let hint = format_backup_next_hint(stack_dir, opts.backup_runner);
            println!("{} {hint}", style.dim("Next:"));
        } else if let Some(hint) = format_next_hint(ir, app_updated_existing) {
            println!("{} {hint}", style.dim("Next:"));
        }
    }

    Ok(())
}

fn format_backup_next_hint(stack_dir: &Path, backup_runner: Option<&Path>) -> String {
    let runner_missing = backup_runner.is_some_and(|runner| {
        !fs::symlink_metadata(runner)
            .map(|m| m.file_type().is_file())
            .unwrap_or(false)
    });
    let creds_missing = ["backup.pub", "rclone.conf", "backup.env"]
        .into_iter()
        .any(|name| {
            !fs::symlink_metadata(stack_dir.join(name))
                .map(|m| m.file_type().is_file())
                .unwrap_or(false)
        });

    if runner_missing || creds_missing {
        "run 'scripts/setup-backup.sh' to install stack-backup.sh and configure credentials, then run 'makeshack backup' (or 'systemctl --user enable --now stack-backup.timer' to schedule).".to_string()
    } else {
        "run 'makeshack backup' to verify (or 'systemctl --user enable --now stack-backup.timer' to schedule).".to_string()
    }
}

pub fn format_next_hint(ir: &StackIr, updated_existing: bool) -> Option<String> {
    let units = format_start_units_hint(ir)?;
    if updated_existing {
        Some(format!(
            "systemctl --user restart {units} (or start if not running; Caddy uses admin off)"
        ))
    } else {
        Some(format!("systemctl --user start {units}"))
    }
}

pub fn format_start_units_hint(ir: &StackIr) -> Option<String> {
    let mut units: Vec<String> = ir.services.keys().map(|k| format!("{k}.service")).collect();
    if ir.caddy.is_some() {
        units.push("caddy.service".to_string());
    }
    if units.is_empty() {
        None
    } else {
        Some(units.join(" "))
    }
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
                TargetKind::UserSystemd => root
                    .join(fixture_rel)
                    .join("systemd-user")
                    .join(&file.filename),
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
    fn rejects_legacy_v01_keys_and_schema_version() {
        let legacy_raw = r#"
network = "makeshack"
"#;
        let err = parse_stack(legacy_raw).unwrap_err();
        assert!(err.contains("network"), "unexpected error: {err}");

        let old_ver = r#"
schema_version = "0.1"
"#;
        let ver_err = parse_stack(old_ver).unwrap_err();
        assert!(
            ver_err.contains("unsupported schema_version"),
            "unexpected error: {ver_err}"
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
        let base = temp_test_dir("stale");
        let systemd_dir = base.join("systemd");
        let stack_dir = base.join("stack");
        fs::create_dir_all(&systemd_dir).unwrap();

        let stale_managed = systemd_dir.join("old-worker.container");
        let unmanaged = systemd_dir.join("custom.container");
        let leftover_tmp = systemd_dir.join(".rails.container.makeshack-tmp.999.0");
        fs::write(
            &stale_managed,
            format!("{MANAGED_HEADER}[Container]\nImage=alpine\n"),
        )
        .unwrap();
        fs::write(&unmanaged, "[Container]\nImage=alpine\n").unwrap();
        fs::write(
            &leftover_tmp,
            format!("{MANAGED_HEADER}[Container]\nImage=alpine\n"),
        )
        .unwrap();

        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let config_path = root.join("makeshack.toml");
        run_apply(
            &config_path,
            &systemd_dir,
            &stack_dir,
            None,
            true,
            false,
            false,
        )
        .unwrap();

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
        run_apply(
            &config_path,
            &systemd_dir,
            &stack_dir,
            None,
            true,
            false,
            false,
        )
        .unwrap();
        assert!(!systemd_dir.exists());
        assert!(!stack_dir.exists());

        // Unmanaged file blocks apply without --force
        fs::create_dir_all(&stack_dir).unwrap();
        let caddyfile = stack_dir.join("Caddyfile");
        fs::write(&caddyfile, "localhost:80 {\n}\n").unwrap();
        let err = run_apply(
            &config_path,
            &systemd_dir,
            &stack_dir,
            None,
            false,
            false,
            false,
        )
        .unwrap_err();
        assert!(err.contains("--force"), "unexpected error: {err}");
        assert!(
            !systemd_dir.exists(),
            "pre-flight failure must not write units"
        );

        // --force adopts unmanaged file
        run_apply(
            &config_path,
            &systemd_dir,
            &stack_dir,
            None,
            false,
            true,
            false,
        )
        .unwrap();
        let adopted = fs::read_to_string(&caddyfile).unwrap();
        assert!(adopted.starts_with(MANAGED_HEADER));

        // Second apply is idempotent (no temp files left behind)
        run_apply(
            &config_path,
            &systemd_dir,
            &stack_dir,
            None,
            false,
            false,
            false,
        )
        .unwrap();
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

        let err = run_apply(
            &config_path,
            &systemd_dir,
            &stack_dir,
            None,
            false,
            false,
            false,
        )
        .unwrap_err();
        assert!(err.contains("symlink"), "unexpected error: {err}");
        assert!(!dangling_target.exists());

        run_apply(
            &config_path,
            &systemd_dir,
            &stack_dir,
            None,
            false,
            true,
            false,
        )
        .unwrap();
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

    #[test]
    fn rejects_host_network_with_ports_and_infers_caddy_after() {
        let host_ports_raw = r#"
[services.app]
image = "alpine"
network = "host"
ports = ["8080:8080"]
"#;
        let err = parse_stack(host_ports_raw).unwrap_err();
        assert!(err.contains("host"), "unexpected error: {err}");

        let upstream_raw = r#"
[networks.net]

[services.backend]
image = "alpine"
container_name = "my-backend"
networks = ["net"]

[caddy]
image = "docker.io/library/caddy:2-alpine"
networks = ["net"]
ports = ["8443:8443"]

[[caddy.routes]]
host = "localhost:8443"
tls = "internal"
upstream = "http://my-backend:8080/api"
"#;
        let ir = parse_stack(upstream_raw).expect("valid config should parse");
        let caddy = ir.caddy.expect("caddy should be present");
        assert_eq!(caddy.after, vec!["backend".to_string()]);
    }

    #[test]
    fn validates_unit_keys_empty_fields_and_caddy_routes() {
        for bad_key in [
            "../evil",
            "sub/dir",
            ".hidden",
            "foo..bar",
            "worker@1",
            "bad name",
            "-leading-dash",
        ] {
            let svc_toml = format!("[services.\"{bad_key}\"]\nimage = \"alpine\"\n");
            assert!(
                parse_stack(&svc_toml).is_err(),
                "expected service key '{bad_key}' to be rejected"
            );
            let net_toml = format!("[networks.\"{bad_key}\"]\n");
            assert!(
                parse_stack(&net_toml).is_err(),
                "expected network key '{bad_key}' to be rejected"
            );
            let vol_toml = format!("[volumes.\"{bad_key}\"]\n");
            assert!(
                parse_stack(&vol_toml).is_err(),
                "expected volume key '{bad_key}' to be rejected"
            );
        }

        // Valid keys with dots, underscores, and hyphens remain accepted
        let good_key_toml = r#"
[networks."app_net-1.0"]
[volumes.pg_data-1]
[services."api-v1.0_beta"]
image = "alpine"
container_name = "api-v1.0_beta"
networks = ["app_net-1.0"]
volumes = ["pg_data-1:/data"]
"#;
        assert!(parse_stack(good_key_toml).is_ok());

        for (label, raw) in [
            ("empty image", "[services.app]\nimage = \"\"\n"),
            (
                "empty container_name",
                "[services.app]\nimage = \"alpine\"\ncontainer_name = \"\"\n",
            ),
            ("empty net name", "[networks.n]\nname = \"\"\n"),
            ("empty vol name", "[volumes.v]\nname = \"\"\n"),
            (
                "empty env key",
                "[services.app]\nimage = \"alpine\"\nenv = { \"\" = \"v\" }\n",
            ),
            ("empty caddy image", "[caddy]\nimage = \"\"\n"),
            (
                "brace in caddy host",
                "[caddy]\nimage = \"caddy:2\"\n[[caddy.routes]]\nhost = \"a.com {\"\nupstream = \"app:80\"\n",
            ),
            (
                "space in caddy host",
                "[caddy]\nimage = \"caddy:2\"\n[[caddy.routes]]\nhost = \"a.com b.com\"\nupstream = \"app:80\"\n",
            ),
            (
                "brace in caddy upstream",
                "[caddy]\nimage = \"caddy:2\"\n[[caddy.routes]]\nhost = \"a.com\"\nupstream = \"app:80}\"\n",
            ),
            (
                "space in caddy path",
                "[caddy]\nimage = \"caddy:2\"\n[[caddy.routes]]\nhost = \"a.com\"\npath = \"/a /b\"\nupstream = \"app:80\"\n",
            ),
            (
                "brace in caddy tls",
                "[caddy]\nimage = \"caddy:2\"\n[[caddy.routes]]\nhost = \"a.com\"\ntls = \"internal {\"\nupstream = \"app:80\"\n",
            ),
            (
                "empty caddy root",
                "[caddy]\nimage = \"caddy:2\"\n[[caddy.routes]]\nhost = \"a.com\"\nroot = \"\"\n",
            ),
        ] {
            assert!(
                parse_stack(raw).is_err(),
                "expected {label} to fail validation"
            );
        }

        // Cert/key pair syntax with space in tls remains valid
        let custom_tls = r#"
[caddy]
image = "docker.io/library/caddy:2-alpine"

[[caddy.routes]]
host = "example.com"
tls = "/etc/certs/fullchain.pem /etc/certs/privkey.pem"
upstream = "app:8080"
"#;
        assert!(parse_stack(custom_tls).is_ok());

        for (label, raw) in [
            (
                "empty volume dest",
                "[volumes.pgdata]\n[services.app]\nimage = \"alpine\"\nvolumes = [\"pgdata:\"]\n",
            ),
            (
                "empty volume dest with opts",
                "[volumes.pgdata]\n[services.app]\nimage = \"alpine\"\nvolumes = [\"pgdata::ro\"]\n",
            ),
            (
                "empty volume src",
                "[services.app]\nimage = \"alpine\"\nvolumes = [\":/data\"]\n",
            ),
            (
                "empty service port",
                "[services.app]\nimage = \"alpine\"\nports = [\"\"]\n",
            ),
            (
                "empty env_file",
                "[services.app]\nimage = \"alpine\"\nenv_files = [\"\"]\n",
            ),
            (
                "empty device",
                "[services.app]\nimage = \"alpine\"\ndevices = [\"\"]\n",
            ),
            (
                "empty restart",
                "[services.app]\nimage = \"alpine\"\nrestart = \"\"\n",
            ),
            (
                "empty healthcheck cmd",
                "[services.app]\nimage = \"alpine\"\n[services.app.healthcheck]\ncmd = \"\"\n",
            ),
            (
                "empty healthcheck interval",
                "[services.app]\nimage = \"alpine\"\n[services.app.healthcheck]\ncmd = \"true\"\ninterval = \"\"\n",
            ),
            (
                "empty healthcheck start_period",
                "[services.app]\nimage = \"alpine\"\n[services.app.healthcheck]\ncmd = \"true\"\nstart_period = \"\"\n",
            ),
            (
                "empty healthcheck timeout",
                "[services.app]\nimage = \"alpine\"\n[services.app.healthcheck]\ncmd = \"true\"\ntimeout = \"\"\n",
            ),
            (
                "empty caddy port",
                "[caddy]\nimage = \"caddy:2\"\nports = [\"\"]\n",
            ),
        ] {
            assert!(
                parse_stack(raw).is_err(),
                "expected {label} to fail validation"
            );
        }
    }

    #[test]
    fn extract_upstream_host_handles_ws_and_ipv6() {
        assert_eq!(extract_upstream_host("ws://backend:3000/ws"), "backend");
        assert_eq!(extract_upstream_host("wss://backend:3443/ws"), "backend");
        assert_eq!(extract_upstream_host("http://[::1]:8080/api"), "::1");
        assert_eq!(extract_upstream_host("[::1]:8080"), "::1");
        assert_eq!(extract_upstream_host("app:8080"), "app");
    }

    #[test]
    fn detects_non_utf8_stale_managed_unit() {
        let base = temp_test_dir("stale-non-utf8");
        let systemd_dir = base.join("systemd");
        fs::create_dir_all(&systemd_dir).unwrap();

        let bad_utf8 = systemd_dir.join("legacy.container");
        let mut bytes = MANAGED_HEADER.as_bytes().to_vec();
        bytes.extend_from_slice(&[0xff, 0xfe, b'\n']);
        fs::write(&bad_utf8, bytes).unwrap();

        let stale = find_stale_managed_units(&systemd_dir, &[]).unwrap();
        assert_eq!(stale, vec![bad_utf8]);

        let _ = fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn write_atomic_preserves_existing_file_mode() {
        use std::os::unix::fs::PermissionsExt;

        let base = temp_test_dir("preserve-mode");
        fs::create_dir_all(&base).unwrap();
        let target = base.join("unit.container");
        fs::write(&target, "old\n").unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).unwrap();

        write_atomic(&target, b"new\n").unwrap();
        let mode = fs::metadata(&target).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn formats_start_units_hint_for_stacks() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));

        let demo_raw = fs::read_to_string(root.join("makeshack.toml")).unwrap();
        let demo_ir = parse_stack(&demo_raw).unwrap();
        assert_eq!(
            format_start_units_hint(&demo_ir).as_deref(),
            Some("postgres.service rails.service caddy.service")
        );

        let static_raw =
            fs::read_to_string(root.join("tests/fixtures/static_site/makeshack.toml")).unwrap();
        let static_ir = parse_stack(&static_raw).unwrap();
        assert_eq!(
            format_start_units_hint(&static_ir).as_deref(),
            Some("caddy.service")
        );

        let empty_ir = parse_stack("").unwrap();
        assert_eq!(format_start_units_hint(&empty_ir), None);
    }

    #[test]
    fn parses_app_starter_template() {
        let raw = include_str!("templates/app.toml");
        let ir = parse_stack(raw).expect("app.toml starter should parse cleanly");
        let rendered = render_all(&ir);
        let caddyfile = rendered
            .iter()
            .find(|f| f.filename == "Caddyfile")
            .expect("Caddyfile should be rendered");
        assert!(caddyfile.content.contains("admin off"));
        assert!(caddyfile.content.contains("reverse_proxy app:8080"));
    }

    #[test]
    fn parses_and_isolates_multi_app_example() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let raw = fs::read_to_string(root.join("examples/makeshack.multi-app.toml"))
            .expect("multi-app example should be readable");
        let ir = parse_stack(&raw).expect("multi-app example should parse cleanly");
        let rendered = render_all(&ir);

        let by_name = |name: &str| {
            rendered
                .iter()
                .find(|f| f.filename == name)
                .unwrap_or_else(|| panic!("missing rendered file {name}"))
        };

        let caddyfile = by_name("Caddyfile");
        assert!(caddyfile.content.contains("admin off"));
        assert!(caddyfile.content.contains("root * /srv/static"));
        assert!(caddyfile.content.contains("reverse_proxy blog:8080"));
        assert!(caddyfile.content.contains("reverse_proxy api:3000"));

        assert_eq!(by_name("blog.network").kind, TargetKind::Systemd);
        assert_eq!(by_name("api.network").kind, TargetKind::Systemd);

        let blog_unit = by_name("blog.container");
        assert!(blog_unit.content.contains("Network=blog.network"));
        assert!(!blog_unit.content.contains("Network=api.network"));

        let api_unit = by_name("api.container");
        assert!(api_unit.content.contains("Network=api.network"));
        assert!(!api_unit.content.contains("Network=blog.network"));

        let caddy_unit = by_name("caddy.container");
        assert!(caddy_unit.content.contains("Network=blog.network"));
        assert!(caddy_unit.content.contains("Network=api.network"));
        assert!(caddy_unit.content.contains("After=api.service"));
        assert!(caddy_unit.content.contains("After=blog.service"));
    }

    #[test]
    fn has_managed_header_checks_prefix_on_managed_and_unmanaged_files() {
        let dir = std::env::temp_dir().join(format!(
            "makeshack-header-check-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let managed = dir.join("managed.container");
        fs::write(
            &managed,
            format!("{MANAGED_HEADER}[Container]\nImage=alpine\n"),
        )
        .unwrap();
        assert!(has_managed_header(&managed).unwrap());

        let short = dir.join("short.txt");
        fs::write(&short, "short").unwrap();
        assert!(!has_managed_header(&short).unwrap());

        let empty = dir.join("empty.txt");
        fs::write(&empty, "").unwrap();
        assert!(!has_managed_header(&empty).unwrap());

        let no_newline = dir.join("no_newline.txt");
        fs::write(&no_newline, "# managed-by: makeshack ").unwrap();
        assert!(!has_managed_header(&no_newline).unwrap());

        let unmanaged_large = dir.join("unmanaged_large.bin");
        fs::write(&unmanaged_large, vec![b'x'; 65 * 1024]).unwrap();
        assert!(!has_managed_header(&unmanaged_large).unwrap());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn renders_mixed_caddy_path_and_fallback_routes_with_handle() {
        let raw = r#"
[caddy]
image = "docker.io/library/caddy:2-alpine"

[[caddy.routes]]
host = "app.example.com"
upstream = "web:8080"

[[caddy.routes]]
host = "app.example.com"
path = "/api/*"
upstream = "api:3000"

[[caddy.routes]]
host = "app.example.com"
path = "/static/*"
root = "/srv/static"
"#;
        let ir = parse_stack(raw).expect("mixed routes should parse");
        let rendered = render_all(&ir);
        let caddyfile = rendered
            .iter()
            .find(|f| f.filename == "Caddyfile")
            .expect("Caddyfile should be rendered");
        let body = caddyfile.content.strip_prefix(MANAGED_HEADER).unwrap();
        assert_eq!(
            body,
            "{\n\tadmin off\n}\n\napp.example.com {\n\thandle /api/* {\n\t\treverse_proxy api:3000\n\t}\n\thandle /static/* {\n\t\troot * /srv/static\n\t\tfile_server\n\t}\n\thandle {\n\t\treverse_proxy web:8080\n\t}\n}\n"
        );
    }

    #[test]
    fn rejects_duplicate_caddy_paths_and_multiple_pathless_routes() {
        let dup_path = r#"
[caddy]
image = "docker.io/library/caddy:2-alpine"

[[caddy.routes]]
host = "app.example.com"
path = "/api/*"
upstream = "api1:3000"

[[caddy.routes]]
host = "app.example.com"
path = "/api/*"
upstream = "api2:3000"
"#;
        let err = parse_stack(dup_path).unwrap_err();
        assert!(err.contains("duplicate path '/api/*'"), "{err}");

        let dup_pathless = r#"
[caddy]
image = "docker.io/library/caddy:2-alpine"

[[caddy.routes]]
host = "app.example.com"
upstream = "web1:8080"

[[caddy.routes]]
host = "app.example.com"
upstream = "web2:8080"
"#;
        let err = parse_stack(dup_pathless).unwrap_err();
        assert!(err.contains("multiple pathless routes"), "{err}");

        // Same path on different hosts is allowed
        let diff_hosts = r#"
[caddy]
image = "docker.io/library/caddy:2-alpine"

[[caddy.routes]]
host = "a.example.com"
upstream = "a:8080"

[[caddy.routes]]
host = "b.example.com"
upstream = "b:8080"
"#;
        assert!(parse_stack(diff_hosts).is_ok());
    }

    #[test]
    fn rejects_relative_host_volume_mounts() {
        for spec in ["./data:/data", "../shared:/shared:ro", ".:/app"] {
            let svc_raw = format!("[services.app]\nimage = \"alpine\"\nvolumes = [\"{spec}\"]\n");
            let err = parse_stack(&svc_raw).unwrap_err();
            assert!(
                err.contains("relative volume source") && err.contains("absolute"),
                "unexpected error for {spec}: {err}"
            );

            let caddy_raw = format!(
                "[caddy]\nimage = \"docker.io/library/caddy:2-alpine\"\nvolumes = [\"{spec}\"]\n"
            );
            let err = parse_stack(&caddy_raw).unwrap_err();
            assert!(
                err.contains("relative volume source") && err.contains("absolute"),
                "unexpected error for caddy {spec}: {err}"
            );
        }

        // Absolute paths, %h, and declared named volumes remain valid
        let valid = r#"
[volumes.data]

[services.app]
image = "alpine"
volumes = [
  "data:/data",
  "/srv/app:/srv/app:ro",
  "%h/.config/app:/config:ro",
]
"#;
        assert!(parse_stack(valid).is_ok());
    }

    #[test]
    fn rejects_duplicate_network_and_volume_names() {
        let dup_net = r#"
[networks.net_a]
name = "shared-net"

[networks.net_b]
name = "shared-net"
"#;
        let err = parse_stack(dup_net).unwrap_err();
        assert!(err.contains("duplicate NetworkName 'shared-net'"), "{err}");

        let dup_net_implicit = r#"
[networks.appnet]

[networks.other]
name = "appnet"
"#;
        let err = parse_stack(dup_net_implicit).unwrap_err();
        assert!(err.contains("duplicate NetworkName 'appnet'"), "{err}");

        let dup_vol = r#"
[volumes.vol_a]
name = "shared-vol"

[volumes.vol_b]
name = "shared-vol"
"#;
        let err = parse_stack(dup_vol).unwrap_err();
        assert!(err.contains("duplicate VolumeName 'shared-vol'"), "{err}");

        let dup_vol_implicit = r#"
[volumes.pgdata]

[volumes.other]
name = "pgdata"
"#;
        let err = parse_stack(dup_vol_implicit).unwrap_err();
        assert!(err.contains("duplicate VolumeName 'pgdata'"), "{err}");
    }

    #[test]
    fn escapes_systemd_env_and_exec() {
        let raw = r#"
[services.app]
image = "alpine"
exec = "printf '%s' $OK"

[services.app.env]
BACKSLASH = 'a\b'
DOLLAR = 'pa$$word ${HOME} $HOME'
PERCENT = "100%"
PLAIN = "value"
QUOTED = 'say "hi" 50%'
SPACED = "hello world"
"#;
        let ir = parse_stack(raw).expect("service with special env/exec should parse");
        let rendered = render_all(&ir);
        let unit = rendered
            .iter()
            .find(|f| f.filename == "app.container")
            .expect("app.container should be rendered");

        assert!(unit.content.contains("Environment=\"BACKSLASH=a\\\\b\"\n"));
        assert!(unit.content.contains("Environment=PERCENT=100%%\n"));
        assert!(unit.content.contains("Environment=PLAIN=value\n"));
        assert!(unit
            .content
            .contains("Environment=\"QUOTED=say \\\"hi\\\" 50%%\"\n"));
        assert!(unit
            .content
            .contains("Environment=\"SPACED=hello world\"\n"));
        assert!(unit.content.contains("Exec=printf '%%s' $$OK\n"));
        assert!(unit
            .content
            .contains("Environment=\"DOLLAR=pa$$$$word $${HOME} $$HOME\"\n"));
    }

    #[test]
    fn rejects_unknown_fields_in_detailed_depends_on() {
        let raw = r#"
[services.db]
image = "docker.io/library/postgres:17-alpine"

[services.app]
image = "alpine"
depends_on = [{ service = "db", requried = true }]
"#;
        let err = parse_stack(raw).unwrap_err();
        assert!(err.contains("depends_on"), "unexpected error: {err}");
    }

    #[test]
    fn escapes_systemd_percent_and_dollar_in_description_podman_args_and_healthcmd() {
        let raw = r#"
[services.app]
description = "App 100% ready"
image = "alpine"
podman_args = "--log-opt tag={{.Name}}-100%s-$x"

[services.app.healthcheck]
cmd = "date +%s $$"
"#;
        let ir = parse_stack(raw).expect("service with % in unit fields should parse");
        let rendered = render_all(&ir);
        let unit = rendered
            .iter()
            .find(|f| f.filename == "app.container")
            .expect("app.container should be rendered");

        assert!(unit.content.contains("Description=App 100%% ready\n"));
        assert!(unit
            .content
            .contains("PodmanArgs=--log-opt tag={{.Name}}-100%%s-$$x\n"));
        assert!(unit.content.contains("HealthCmd=date +%%s $$$$\n"));
    }

    #[test]
    fn formats_next_hint_for_initial_deploy_and_updates() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let demo_raw = fs::read_to_string(root.join("makeshack.toml")).unwrap();
        let demo_ir = parse_stack(&demo_raw).unwrap();

        assert_eq!(
            format_next_hint(&demo_ir, false).as_deref(),
            Some("systemctl --user start postgres.service rails.service caddy.service")
        );
        assert_eq!(
            format_next_hint(&demo_ir, true).as_deref(),
            Some("systemctl --user restart postgres.service rails.service caddy.service (or start if not running; Caddy uses admin off)")
        );
    }

    #[cfg(unix)]
    #[test]
    fn write_atomic_mode_applies_mode_to_new_and_existing_files() {
        use std::os::unix::fs::PermissionsExt;

        let base = temp_test_dir("atomic-mode");
        fs::create_dir_all(&base).unwrap();

        let new_file = base.join("backup.spec");
        write_atomic_mode(&new_file, b"schema\t1\n", Some(0o600)).unwrap();
        let mode = fs::metadata(&new_file).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);

        // Existing file with broader mode is tightened when explicit mode is supplied
        let existing = base.join("adopted.spec");
        fs::write(&existing, "old\n").unwrap();
        fs::set_permissions(&existing, fs::Permissions::from_mode(0o644)).unwrap();
        write_atomic_mode(&existing, b"new\n", Some(0o600)).unwrap();
        let tightened = fs::metadata(&existing).unwrap().permissions().mode() & 0o777;
        assert_eq!(tightened, 0o600);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn backup_preflight_refuses_unmanaged_user_unit_without_partial_writes() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let config_path = root.join("tests/fixtures/backup_app_db/makeshack.toml");
        let base = temp_test_dir("backup-preflight-unmanaged");
        let systemd_dir = base.join("systemd");
        let stack_dir = base.join("stack");
        let user_systemd_dir = base.join("systemd-user");
        fs::create_dir_all(&user_systemd_dir).unwrap();

        let existing = user_systemd_dir.join("stack-backup.service");
        let original = "[Service]\nExecStart=/usr/local/bin/custom-backup.sh\n";
        fs::write(&existing, original).unwrap();

        let err = run_apply(
            &config_path,
            &systemd_dir,
            &stack_dir,
            Some(&user_systemd_dir),
            false,
            false,
            false,
        )
        .unwrap_err();
        assert!(
            err.contains("stack-backup.service") && err.contains("--force"),
            "unexpected error: {err}"
        );
        assert!(
            !systemd_dir.exists(),
            "pre-flight failure must not create or write systemd_dir"
        );
        assert!(
            !stack_dir.exists(),
            "pre-flight failure must not create or write stack_dir"
        );
        assert_eq!(fs::read_to_string(&existing).unwrap(), original);

        let _ = fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn backup_preflight_refuses_dangling_user_unit_symlink_without_partial_writes() {
        use std::os::unix::fs::symlink;

        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let config_path = root.join("tests/fixtures/backup_app_db/makeshack.toml");
        let base = temp_test_dir("backup-preflight-symlink");
        let systemd_dir = base.join("systemd");
        let stack_dir = base.join("stack");
        let user_systemd_dir = base.join("systemd-user");
        fs::create_dir_all(&user_systemd_dir).unwrap();

        let dangling_target = base.join("missing-target");
        let linked = user_systemd_dir.join("stack-backup.timer");
        symlink(&dangling_target, &linked).unwrap();

        let err = run_apply(
            &config_path,
            &systemd_dir,
            &stack_dir,
            Some(&user_systemd_dir),
            false,
            false,
            false,
        )
        .unwrap_err();
        assert!(
            err.contains("symlink") && err.contains("stack-backup.timer"),
            "unexpected error: {err}"
        );
        assert!(!systemd_dir.exists());
        assert!(!stack_dir.exists());
        assert!(!dangling_target.exists());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn detects_stale_managed_backup_files_without_deleting_when_backup_removed() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let backup_cfg = root.join("tests/fixtures/backup_app_db/makeshack.toml");
        let no_backup_cfg = root.join("makeshack.toml");
        let base = temp_test_dir("stale-backup");
        let systemd_dir = base.join("systemd");
        let stack_dir = base.join("stack");
        let user_systemd_dir = base.join("systemd-user");

        // Initial apply with [backup] writes backup.spec and user units
        run_apply(
            &backup_cfg,
            &systemd_dir,
            &stack_dir,
            Some(&user_systemd_dir),
            false,
            false,
            false,
        )
        .unwrap();

        let spec = stack_dir.join("backup.spec");
        let svc = user_systemd_dir.join("stack-backup.service");
        let timer = user_systemd_dir.join("stack-backup.timer");
        assert!(spec.is_file());
        assert!(svc.is_file());
        assert!(timer.is_file());

        // Apply config without [backup]: warns, never deletes
        let ir = load_stack(&no_backup_cfg).unwrap();
        let rendered = render_all(&ir);
        let stale = find_stale_managed_backup_files(&stack_dir, Some(&user_systemd_dir), &rendered)
            .unwrap();
        assert_eq!(stale, vec![spec.clone(), svc.clone(), timer.clone()]);

        run_apply(
            &no_backup_cfg,
            &systemd_dir,
            &stack_dir,
            Some(&user_systemd_dir),
            false,
            false,
            false,
        )
        .unwrap();
        assert!(spec.exists(), "backup.spec must never be auto-deleted");
        assert!(
            svc.exists(),
            "stack-backup.service must never be auto-deleted"
        );
        assert!(
            timer.exists(),
            "stack-backup.timer must never be auto-deleted"
        );

        // Unmanaged backup files are ignored
        fs::write(&spec, "schema\t1\n").unwrap();
        fs::write(&svc, "[Service]\nExecStart=/bin/true\n").unwrap();
        fs::write(&timer, "[Timer]\nOnCalendar=daily\n").unwrap();
        let stale_after =
            find_stale_managed_backup_files(&stack_dir, Some(&user_systemd_dir), &rendered)
                .unwrap();
        assert!(stale_after.is_empty());

        let _ = fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn apply_tightens_drifted_backup_spec_mode_when_content_matches() {
        use std::os::unix::fs::PermissionsExt;

        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let backup_cfg = root.join("tests/fixtures/backup_app_db/makeshack.toml");
        let base = temp_test_dir("backup-mode-drift");
        let systemd_dir = base.join("systemd");
        let stack_dir = base.join("stack");
        let user_systemd_dir = base.join("systemd-user");

        run_apply(
            &backup_cfg,
            &systemd_dir,
            &stack_dir,
            Some(&user_systemd_dir),
            false,
            false,
            false,
        )
        .unwrap();

        let spec = stack_dir.join("backup.spec");
        fs::set_permissions(&spec, fs::Permissions::from_mode(0o644)).unwrap();

        // Dry-run leaves drifted permissions untouched
        run_apply(
            &backup_cfg,
            &systemd_dir,
            &stack_dir,
            Some(&user_systemd_dir),
            true,
            false,
            false,
        )
        .unwrap();
        assert_eq!(
            fs::metadata(&spec).unwrap().permissions().mode() & 0o777,
            0o644
        );

        // Real apply rewrites backup.spec and restores 0600 even though bytes match
        run_apply(
            &backup_cfg,
            &systemd_dir,
            &stack_dir,
            Some(&user_systemd_dir),
            false,
            false,
            false,
        )
        .unwrap();
        assert_eq!(
            fs::metadata(&spec).unwrap().permissions().mode() & 0o777,
            0o600
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn formats_backup_next_hint_based_on_runner_and_credentials() {
        let base = temp_test_dir("backup-next-hint");
        let stack_dir = base.join("stack");
        fs::create_dir_all(&stack_dir).unwrap();
        let runner = base.join("stack-backup.sh");

        // Both missing -> setup-backup.sh before makeshack backup
        let hint_both_missing = format_backup_next_hint(&stack_dir, Some(&runner));
        let setup_idx = hint_both_missing.find("scripts/setup-backup.sh").unwrap();
        let backup_idx = hint_both_missing.find("makeshack backup").unwrap();
        assert!(setup_idx < backup_idx, "got: {hint_both_missing}");

        // Runner present, credentials missing -> setup-backup.sh
        fs::write(&runner, "#!/bin/sh\necho 1\n").unwrap();
        let hint_creds_missing = format_backup_next_hint(&stack_dir, Some(&runner));
        assert!(
            hint_creds_missing.contains("scripts/setup-backup.sh"),
            "got: {hint_creds_missing}"
        );

        // Partial credentials -> setup-backup.sh
        fs::write(stack_dir.join("backup.pub"), "age1test\n").unwrap();
        fs::write(stack_dir.join("rclone.conf"), "[backups]\n").unwrap();
        let hint_partial = format_backup_next_hint(&stack_dir, Some(&runner));
        assert!(
            hint_partial.contains("scripts/setup-backup.sh"),
            "got: {hint_partial}"
        );

        // Runner and all credentials present -> direct makeshack backup hint
        fs::write(stack_dir.join("backup.env"), "BACKUP_BUCKET=b\n").unwrap();
        let hint_ready = format_backup_next_hint(&stack_dir, Some(&runner));
        assert!(
            !hint_ready.contains("setup-backup.sh") && hint_ready.contains("makeshack backup"),
            "got: {hint_ready}"
        );

        // Runner missing with all credentials present -> setup-backup.sh
        fs::remove_file(&runner).unwrap();
        let hint_runner_missing = format_backup_next_hint(&stack_dir, Some(&runner));
        assert!(
            hint_runner_missing.contains("scripts/setup-backup.sh"),
            "got: {hint_runner_missing}"
        );

        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            let target = base.join("real-runner.sh");
            fs::write(&target, "#!/bin/sh\necho 1\n").unwrap();
            symlink(&target, &runner).unwrap();
            let hint_symlink = format_backup_next_hint(&stack_dir, Some(&runner));
            assert!(
                hint_symlink.contains("scripts/setup-backup.sh"),
                "got: {hint_symlink}"
            );

            // Regular runner + symlinked credential -> setup-backup.sh
            fs::remove_file(&runner).unwrap();
            fs::write(&runner, "#!/bin/sh\necho 1\n").unwrap();
            let cred_target = base.join("real-backup.pub");
            let cred_path = stack_dir.join("backup.pub");
            fs::write(&cred_target, "age1test\n").unwrap();
            fs::remove_file(&cred_path).unwrap();
            symlink(&cred_target, &cred_path).unwrap();
            let hint_cred_symlink = format_backup_next_hint(&stack_dir, Some(&runner));
            assert!(
                hint_cred_symlink.contains("scripts/setup-backup.sh"),
                "got: {hint_cred_symlink}"
            );
        }

        let _ = fs::remove_dir_all(&base);
    }
}
