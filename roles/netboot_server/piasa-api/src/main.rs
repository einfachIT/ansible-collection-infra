use axum::{
    extract::Path,
    http::StatusCode,
    response::{Html, IntoResponse, Json},
    routing::{delete, get, post},
    Router,
};
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::PathBuf;
use std::process::Command;
use std::sync::OnceLock;
use tower_http::cors::CorsLayer;
use tracing::{error, info, instrument};
use utoipa::{OpenApi, ToSchema};

// ---------------------------------------------------------------------------
// Global state
// ---------------------------------------------------------------------------

static STATE: OnceLock<AppState> = OnceLock::new();

fn get_state() -> &'static AppState {
    STATE.get().expect("AppState not initialized")
}

#[derive(Debug, Clone)]
pub struct AppState {
    pub data_dir: PathBuf,
}

impl AppState {
    pub fn new() -> Self {
        let data_dir = std::env::var("PIAAS_DATA_DIR")
            .unwrap_or_else(|_| "/data".to_string())
            .into();
        Self { data_dir }
    }

    pub fn tftp_root(&self) -> PathBuf {
        self.data_dir.join("tftpboot")
    }

    pub fn nfs_root(&self) -> PathBuf {
        self.data_dir.join("nfs")
    }

    pub fn images_root(&self) -> PathBuf {
        self.data_dir.join("images")
    }

    pub fn config_root(&self) -> PathBuf {
        self.data_dir.join("config")
    }

    pub fn nodes_dir(&self) -> PathBuf {
        self.config_root().join("nodes")
    }

    pub fn fstab_path(&self) -> PathBuf {
        self.config_root().join("fstab")
    }
}

// ---------------------------------------------------------------------------
// Request / Response schemas (mirrors the Python pydantic models)
// ---------------------------------------------------------------------------

#[derive(Debug, Serialize, Deserialize, ToSchema)]
struct ImageMapping {
    instance: String,
    image: String,
}

#[derive(Debug, Serialize, Deserialize, ToSchema)]
struct NodeMapping {
    instance: String,
    mapped: bool,
    serial: String,
    info: String,
}

#[derive(Debug, Serialize, Deserialize, ToSchema)]
struct NodeInfo {
    serial: String,
    info: String,
}

#[derive(Debug, Serialize, Deserialize, ToSchema)]
struct PowerState {
    serial: String,
    state: String,
}

#[derive(Debug, Deserialize, ToSchema)]
struct CreatePayload {
    instance: String,
    image: String,
}

#[derive(Debug, Deserialize, ToSchema)]
struct NodeActionPayload {
    instance: String,
    serial: String,
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

fn source_node_env(data_dir: &std::path::Path, serial: &str) -> HashMap<String, String> {
    let mut env = HashMap::new();
    let node_file = data_dir.join("config").join("nodes").join(serial);
    if !node_file.exists() {
        return env;
    }
    let content = match fs::read_to_string(&node_file) {
        Ok(c) => c,
        Err(e) => {
            error!("Failed to read node env file {:?}: {}", node_file, e);
            return env;
        }
    };
    for line in content.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') || !line.contains('=') {
            continue;
        }
        let (key, val) = line.split_once('=').unwrap();
        let key = key.trim();
        let val = val.trim().trim_matches(|c| c == '"' || c == '\'');
        env.insert(key.to_string(), val.to_string());
    }
    env
}

fn walk_tftp_for_target(tftp_root: &std::path::Path, target: &std::path::Path) -> Option<String> {
    for entry in fs::read_dir(tftp_root).ok()?.flatten() {
        let entry_path = entry.path();
        if !entry_path.is_dir() {
            continue;
        }
        for sub in fs::read_dir(&entry_path).ok()?.flatten() {
            let sub_path = sub.path();
            if sub_path.is_symlink() {
                if let Ok(link_target) = sub_path.read_link() {
                    let link_abs = link_target.canonicalize().ok()?;
                    let target_canonical = target.canonicalize().ok()?;
                    if link_abs == target_canonical {
                        return Some(entry.file_name().to_string_lossy().to_string());
                    }
                }
            }
        }
    }
    None
}

fn run_piasa(args: &[&str]) -> bool {
    let full_args: Vec<&str> = std::iter::once("piaas_instance")
        .chain(args.iter().copied())
        .collect();
    let status = Command::new("sudo")
        .args(&full_args)
        .status();
    match status {
        Ok(s) => s.success(),
        Err(e) => {
            error!("Failed to execute piaas_instance {:?}: {}", full_args, e);
            false
        }
    }
}

// ---------------------------------------------------------------------------
// Handlers - read-only resources
// ---------------------------------------------------------------------------

#[utoipa::path(
    get,
    tag = "piasa",
    path = "/api/images",
    responses(
        (status = 200, description = "List of available images", body = Vec<String>),
    ),
)]
#[instrument]
async fn get_images() -> Json<Vec<String>> {
    let state = get_state();
    let images_root = state.images_root();
    if !images_root.exists() {
        return Json(vec![]);
    }
    match fs::read_dir(&images_root) {
        Ok(entries) => {
            let images: Vec<String> = entries
                .filter_map(|e| e.ok())
                .filter_map(|e| {
                    e.file_name()
                        .to_str()
                        .map(|s| s.to_string())
                })
                .collect();
            Json(images)
        }
        Err(e) => {
            error!("Failed to read images dir: {}", e);
            Json(vec![])
        }
    }
}

#[utoipa::path(
    get,
    tag = "piasa",
    path = "/api/instances",
    responses(
        (status = 200, description = "List of instances", body = Vec<String>),
    ),
)]
async fn get_instances() -> Json<Vec<String>> {
    let state = get_state();
    let nfs_root = state.nfs_root();
    if !nfs_root.exists() {
        return Json(vec![]);
    }
    match fs::read_dir(&nfs_root) {
        Ok(entries) => {
            let instances: Vec<String> = entries
                .filter_map(|e| e.ok())
                .filter_map(|e| {
                    let name = e.file_name().to_string_lossy().to_string();
                    if name.contains("upper")
                        || name.contains("work")
                        || name.contains("bak")
                    {
                        None
                    } else {
                        Some(name)
                    }
                })
                .collect();
            Json(instances)
        }
        Err(e) => {
            error!("Failed to read instances dir: {}", e);
            Json(vec![])
        }
    }
}

#[utoipa::path(
    get,
    tag = "piasa",
    path = "/api/instances/{instance}/image",
    params(
        ("instance" = String, Path, description = "Instance name"),
    ),
    responses(
        (status = 200, description = "Image mapping for the instance", body = ImageMapping),
    ),
)]
async fn get_instance_image(
    Path(instance): Path<String>,
) -> Json<ImageMapping> {
    let state = get_state();
    let mut image = String::new();
    let fstab_path = state.fstab_path();
    if !fstab_path.exists() {
        return Json(ImageMapping { instance, image });
    }
    let match_str = format!(
        " {}/ {} ",
        state.nfs_root().join(&instance).display(),
        instance
    );
    if let Ok(content) = fs::read_to_string(&fstab_path) {
        let lower_re = Regex::new(r"lowerdir=([^,]+)").unwrap();
        for line in content.lines() {
            if line.contains(&match_str) && line.contains("lowerdir=") {
                if let Some(cap) = lower_re.captures(line) {
                    let lowerdir = cap.get(1).map(|m| m.as_str()).unwrap_or("");
                    if let Some(img) = std::path::Path::new(lowerdir).file_name() {
                        image = img.to_string_lossy().to_string();
                    }
                }
            }
        }
    }
    Json(ImageMapping { instance, image })
}

#[utoipa::path(
    get,
    tag = "piasa",
    path = "/api/instances/{instance}/node",
    params(
        ("instance" = String, Path, description = "Instance name"),
    ),
    responses(
        (status = 200, description = "Node mapping for the instance", body = NodeMapping),
    ),
)]
async fn get_instance_node(
    Path(instance): Path<String>,
) -> Json<NodeMapping> {
    let state = get_state();
    let target = state.nfs_root().join(&instance).join("boot/firmware");
    let tftp_root = state.tftp_root();
    if let Some(serial) = walk_tftp_for_target(&tftp_root, &target) {
        let env = source_node_env(&state.data_dir, &serial);
        let info = env
            .get("NODEINFO")
            .cloned()
            .unwrap_or_else(|| serial.clone());
        return Json(NodeMapping {
            instance,
            mapped: true,
            serial,
            info,
        });
    }
    Json(NodeMapping {
        instance,
        mapped: false,
        serial: String::new(),
        info: String::new(),
    })
}

#[utoipa::path(
    get,
    tag = "piasa",
    path = "/api/nodes/unassigned",
    responses(
        (status = 200, description = "List of unassigned nodes", body = Vec<NodeInfo>),
    ),
)]
async fn get_unassigned_nodes() -> Json<Vec<NodeInfo>> {
    let state = get_state();
    let tftp_root = state.tftp_root();
    let nodes_dir = state.nodes_dir();

    let tftp_nodes: HashSet<String> = fs::read_dir(&tftp_root)
        .ok()
        .map(|d| {
            d.filter_map(|e| e.ok())
                .filter_map(|e| e.file_name().to_str().map(String::from))
                .collect::<HashSet<_>>()
        })
        .unwrap_or_default();

    let config_nodes: Vec<String> = fs::read_dir(&nodes_dir)
        .ok()
        .and_then(|d| {
            Some(
                d.filter_map(|e| e.ok())
                    .filter_map(|e| e.file_name().to_str().map(String::from))
                    .collect(),
            )
        })
        .unwrap_or_default();

    let unassigned: Vec<String> = config_nodes
        .into_iter()
        .filter(|n| !tftp_nodes.contains(n))
        .collect();

    let payload: Vec<NodeInfo> = unassigned
        .iter()
        .map(|n| {
            let env = source_node_env(&state.data_dir, n);
            let info = env.get("NODEINFO").cloned().unwrap_or_else(|| n.clone());
            NodeInfo {
                serial: n.clone(),
                info,
            }
        })
        .collect();

    Json(payload)
}

#[utoipa::path(
    get,
    tag = "piasa",
    path = "/api/nodes/{serial}/power-state",
    params(
        ("serial" = String, Path, description = "Node serial number"),
    ),
    responses(
        (status = 200, description = "Power state of the node", body = PowerState),
    ),
)]
async fn get_node_power_state(
    Path(serial): Path<String>,
) -> Json<PowerState> {
    let state = get_state();
    let env = source_node_env(&state.data_dir, &serial);
    let pwr_get_cmd = match env.get("PWR_GET_CMD") {
        Some(cmd) => cmd.clone(),
        None => {
            return Json(PowerState {
                serial,
                state: "unknown".to_string(),
            });
        }
    };
    let output = match Command::new("sh")
        .arg("-c")
        .arg(&pwr_get_cmd)
        .output()
    {
        Ok(o) => String::from_utf8_lossy(&o.stdout).to_string(),
        Err(_) => {
            return Json(PowerState {
                serial,
                state: "unknown".to_string(),
            });
        }
    };
    let output = output.trim().to_string();
    let state_str = if output.ends_with('1') {
        "on"
    } else if output.ends_with('2') {
        "off"
    } else {
        "unknown"
    };
    Json(PowerState { serial, state: state_str.to_string() })
}

// ---------------------------------------------------------------------------
// Handlers - mutations / actions
// ---------------------------------------------------------------------------

#[utoipa::path(
    post,
    tag = "piasa",
    path = "/api/instances",
    request_body = CreatePayload,
    responses(
        (status = 200, description = "Instance created successfully", body = serde_json::Value),
        (status = 500, description = "Internal server error", body = serde_json::Value),
    ),
)]
async fn create_instance(
    Json(payload): Json<CreatePayload>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let success = run_piasa(&["create", "--name", &payload.instance, "--image", &payload.image]);
    if !success {
        let body = serde_json::json!({
            "status": "error",
            "message": "Failed to run internal instance creation command."
        });
        return Err((
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(body),
        ));
    }
    let body = serde_json::json!({
        "status": "success",
        "message": format!("Instance {} created.", payload.instance)
    });
    Ok(Json(body))
}

#[utoipa::path(
    delete,
    tag = "piasa",
    path = "/api/instances/{instance}",
    params(
        ("instance" = String, Path, description = "Instance name"),
    ),
    responses(
        (status = 200, description = "Instance deleted successfully", body = serde_json::Value),
        (status = 500, description = "Internal server error", body = serde_json::Value),
    ),
)]
async fn delete_instance(
    Path(instance): Path<String>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let success = run_piasa(&["delete", "--name", &instance]);
    if !success {
        let body = serde_json::json!({
            "status": "error",
            "message": "Failed to delete instance from asset tracks."
        });
        return Err((
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(body),
        ));
    }
    let body = serde_json::json!({
        "status": "success",
        "message": format!("Instance {} deleted.", instance)
    });
    Ok(Json(body))
}

#[utoipa::path(
    post,
    tag = "piasa",
    path = "/api/actions/stop",
    request_body = NodeActionPayload,
    responses(
        (status = 200, description = "Node stopped and unassigned", body = serde_json::Value),
        (status = 500, description = "Internal server error", body = serde_json::Value),
    ),
)]
async fn stop_node(
    Json(payload): Json<NodeActionPayload>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let state = get_state();
    let env = source_node_env(&state.data_dir, &payload.serial);
    if let Some(pwr_off) = env.get("PWR_OFF_CMD") {
        let _ = Command::new("sh")
            .arg("-c")
            .arg(pwr_off)
            .stdout(std::process::Stdio::null())
            .output();
    }

    let success =
        run_piasa(&["unassign_node", "-s", &payload.serial]);
    if !success {
        let body = serde_json::json!({
            "status": "error",
            "message": "Failed to execute hardware unassignment steps."
        });
        return Err((
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(body),
        ));
    }
    let body = serde_json::json!({
        "status": "success",
        "message": format!("Node {} unassigned and powered down.", payload.serial)
    });
    Ok(Json(body))
}

#[utoipa::path(
    post,
    tag = "piasa",
    path = "/api/actions/start",
    request_body = NodeActionPayload,
    responses(
        (status = 200, description = "Node started and assigned", body = serde_json::Value),
        (status = 500, description = "Internal server error", body = serde_json::Value),
    ),
)]
async fn start_node(
    Json(payload): Json<NodeActionPayload>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let state = get_state();
    let success = run_piasa(&["assign_node", "-n", &payload.instance, "-s", &payload.serial]);
    if !success {
        let body = serde_json::json!({
            "status": "error",
            "message": "Failed to map node to targeted instance context."
        });
        return Err((
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(body),
        ));
    }
    let env = source_node_env(&state.data_dir, &payload.serial);
    if let Some(pwr_on) = env.get("PWR_ON_CMD") {
        let _ = Command::new("sh")
            .arg("-c")
            .arg(pwr_on)
            .stdout(std::process::Stdio::null())
            .output();
    }
    let body = serde_json::json!({
        "status": "success",
        "message": format!("Node {} assigned to {} and powered up.", payload.serial, payload.instance)
    });
    Ok(Json(body))
}

#[utoipa::path(
    post,
    tag = "piasa",
    path = "/api/actions/factory-reset",
    request_body = CreatePayload,
    responses(
        (status = 200, description = "Instance factory reset successfully", body = serde_json::Value),
        (status = 500, description = "Internal server error", body = serde_json::Value),
    ),
)]
async fn factory_reset(
    Json(payload): Json<CreatePayload>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let _ = run_piasa(&["delete", "--name", &payload.instance]);
    let success =
        run_piasa(&["create", "--name", &payload.instance, "--image", &payload.image]);
    if !success {
        let body = serde_json::json!({
            "status": "error",
            "message": "Factory structural recreation command tracking exception."
        });
        return Err((
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(body),
        ));
    }
    let body = serde_json::json!({
        "status": "success",
        "message": format!("Instance {} successfully reset.", payload.instance)
    });
    Ok(Json(body))
}

// ---------------------------------------------------------------------------
// API Documentation
// ---------------------------------------------------------------------------

#[utoipa::path(
    get,
    tag = "docs",
    path = "/redoc",
    responses(
        (status = 200, description = "Redoc API documentation UI"),
    ),
)]
async fn redoc_ui() -> impl IntoResponse {
    Html(r#"<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>PIASA API Docs (Redoc)</title>
    <script src="https://cdn.jsdelivr.net/npm/redoc@next/bundles/redoc.standalone.js"></script>
    <style> body { margin: 0; padding: 0; } </style>
</head>
<body>
    <redoc spec-url="/openapi.json"></redoc>
</body>
</html>"#)
}

#[utoipa::path(
    get,
    tag = "docs",
    path = "/openapi.json",
    responses(
        (status = 200, description = "OpenAPI specification in JSON format"),
    ),
)]
async fn openapi_json() -> impl IntoResponse {
    let doc = api_doc::ApiDoc::openapi();
    match doc.to_json() {
        Ok(json_str) => (
            StatusCode::OK,
            [(axum::http::header::CONTENT_TYPE, "application/json")],
            json_str
        ),
        Err(_) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            [(axum::http::header::CONTENT_TYPE, "application/json")],
            String::from("{\"error\":\"Failed to serialize OpenAPI spec\"}")
        ),
    }
}

#[utoipa::path(
    get,
    tag = "docs",
    path = "/scalar",
    responses(
        (status = 200, description = "Scalar API documentation UI"),
    ),
)]
async fn scalar_ui() -> impl IntoResponse {
    Html(r#"<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>PIASA API Docs</title>
    <link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/@scalar/api-reference@1.25.111/dist/element/css/full-bundle.css">
</head>
<body>
    <scalar-api-reference
        spec-url="/openapi.json"
        darkMode
        proxy-url="https://api.scalar.com/request-proxy"
    ></scalar-api-reference>
    <script src="https://cdn.jsdelivr.net/npm/@scalar/api-reference@1.25.111/dist/element/index.min.js"></script>
</body>
</html>"#)
}

mod api_doc {
    use super::*;

    #[derive(utoipa::OpenApi)]
    #[openapi(
        paths(
            super::get_images,
            super::get_instances,
            super::create_instance,
            super::delete_instance,
            super::get_instance_image,
            super::get_instance_node,
            super::get_unassigned_nodes,
            super::get_node_power_state,
            super::stop_node,
            super::start_node,
            super::factory_reset,
        ),
        components(schemas(
            ImageMapping,
            NodeMapping,
            NodeInfo,
            PowerState,
            CreatePayload,
            NodeActionPayload,
        )),
        tags(
            (name = "piasa", description = "PIASA management API endpoints"),
        ),
    )]
    pub struct ApiDoc;
}

// ---------------------------------------------------------------------------
// App construction
// ---------------------------------------------------------------------------

fn create_router() -> Router {
    let cors = CorsLayer::new()
        .allow_origin(tower_http::cors::Any)
        .allow_methods([
            axum::http::Method::GET,
            axum::http::Method::POST,
            axum::http::Method::PUT,
            axum::http::Method::DELETE,
            axum::http::Method::OPTIONS,
        ])
        .allow_headers([
            axum::http::header::CONTENT_TYPE,
            axum::http::header::AUTHORIZATION,
            axum::http::header::ACCEPT,
            axum::http::header::ORIGIN,
        ]);

    Router::new()
        .route("/openapi.json", get(openapi_json))
        .route("/scalar", get(scalar_ui))
        .route("/redoc", get(redoc_ui))
        .route("/api/images", get(get_images))
        .route("/api/instances", get(get_instances))
        .route("/api/instances", post(create_instance))
        .route("/api/instances/{instance}", delete(delete_instance))
        .route(
            "/api/instances/{instance}/image",
            get(get_instance_image),
        )
        .route(
            "/api/instances/{instance}/node",
            get(get_instance_node),
        )
        .route("/api/nodes/unassigned", get(get_unassigned_nodes))
        .route(
            "/api/nodes/{serial}/power-state",
            get(get_node_power_state),
        )
        .route("/api/actions/stop", post(stop_node))
        .route("/api/actions/start", post(start_node))
        .route(
            "/api/actions/factory-reset",
            post(factory_reset),
        )
        .layer(cors)
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info")),
        )
        .init();

    let state = AppState::new();
    STATE
        .set(state)
        .expect("AppState already initialized");

    let app = create_router();

    let addr = "0.0.0.0:8080";
    info!("Starting server on {}", addr);

    let listener = match tokio::net::TcpListener::bind(addr).await {
        Ok(l) => l,
        Err(e) => {
            error!("Failed to bind to {}: {}", addr, e);
            std::process::exit(1);
        }
    };

    info!("Server is ready to accept connections");

    let server = axum::serve(listener, app)
        .with_graceful_shutdown(async {
            let mut sigterm = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                .expect("Failed to create signal handler");
            sigterm.recv().await;
        });

    if let Err(e) = server.await {
        error!("Server error: {}", e);
        std::process::exit(1);
    }
}
