// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Wire-compatible Unifideck LAN pairing helpers:
// - UDP LAN discovery beacon (port 11205) matching tools/unifideck-iroh/src/pairing.rs
// - Constant-time, rate-limited 6-digit PIN handoff over HTTP (POST /pair/exchange, port 9877)

use std::collections::HashMap;
use std::fs;
use std::io::Read;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, UdpSocket as StdUdpSocket};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context, Result};
use axum::extract::State;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use tokio::net::{TcpListener, UdpSocket};
use tokio::sync::{Mutex, RwLock};
use tokio::task::JoinHandle;
use tracing::warn;

use crate::node::IrohNode;

pub const DISCOVERY_PORT: u16 = 11205;
pub const DEFAULT_PAIR_PORT: u16 = 9877;
const MAX_PIN_ATTEMPTS: u32 = 5;
const RATE_LIMIT_WINDOW: Duration = Duration::from_secs(300);

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiscoveredPeer {
    pub name: String,
    pub host: String,
    pub pair_port: u16,
    pub mode: String,
    pub node_id: String,
    pub pin_active: bool,
}

#[derive(Debug, Serialize, Deserialize)]
struct BeaconMessage {
    #[serde(rename = "type")]
    kind: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    pair_port: u16,
    #[serde(default)]
    mode: String,
    #[serde(default)]
    node_id: String,
    #[serde(default)]
    pin_active: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct PinSessionInfo {
    pub active: bool,
    pub pin: String,
    pub port: u16,
    pub hosts: Vec<String>,
    pub expires_in_s: u64,
}

struct ActivePinState {
    pin: String,
    expires_at: Option<Instant>,
    failed_attempts: u32,
    window_start: Instant,
    task: Option<JoinHandle<()>>,
}

pub struct PairingManager {
    node: Arc<IrohNode>,
    device_name: String,
    pin_state: Arc<Mutex<Option<ActivePinState>>>,
    beacon_pair_port: Arc<RwLock<Option<u16>>>,
    responder_task: Mutex<Option<JoinHandle<()>>>,
}

fn random_bytes<const N: usize>() -> Result<[u8; N]> {
    let mut buf = [0u8; N];
    let mut f = fs::File::open("/dev/urandom").context("open /dev/urandom")?;
    f.read_exact(&mut buf).context("read /dev/urandom")?;
    Ok(buf)
}

pub fn generate_pin() -> Result<String> {
    let raw = random_bytes::<4>()?;
    let val = u32::from_le_bytes(raw) % 1_000_000;
    Ok(format!("{val:06}"))
}

pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

pub fn detect_lan_ipv4() -> Vec<String> {
    let mut ips = Vec::new();
    for probe in ["1.1.1.1:80", "10.0.0.1:80", "172.16.0.1:80"] {
        if let Ok(sock) = StdUdpSocket::bind("0.0.0.0:0") {
            if sock.connect(probe).is_ok() {
                if let Ok(local) = sock.local_addr() {
                    if let IpAddr::V4(v4) = local.ip() {
                        if !v4.is_loopback() && !v4.is_unspecified() {
                            let s = v4.to_string();
                            if !ips.contains(&s) {
                                ips.push(s);
                            }
                        }
                    }
                }
            }
        }
    }
    if ips.is_empty() {
        ips.push("127.0.0.1".to_string());
    }
    ips
}

#[derive(Deserialize)]
struct ExchangeRequest {
    pin: String,
}

#[derive(Clone)]
struct PinHttpState {
    node: Arc<IrohNode>,
    pin_state: Arc<Mutex<Option<ActivePinState>>>,
}

async fn handle_pin_exchange(
    State(st): State<PinHttpState>,
    Json(req): Json<ExchangeRequest>,
) -> Response {
    let submitted: String = req.pin.chars().filter(|c| c.is_ascii_digit()).collect();
    {
        let mut guard = st.pin_state.lock().await;
        let Some(active) = guard.as_mut() else {
            return (
                StatusCode::SERVICE_UNAVAILABLE,
                Json(serde_json::json!({"ok": false, "error": "pairing_closed"})),
            )
                .into_response();
        };
        if let Some(exp) = active.expires_at {
            if Instant::now() > exp {
                return (
                    StatusCode::GONE,
                    Json(serde_json::json!({"ok": false, "error": "pin_expired"})),
                )
                    .into_response();
            }
        }
        if active.window_start.elapsed() > RATE_LIMIT_WINDOW {
            active.failed_attempts = 0;
            active.window_start = Instant::now();
        }
        if active.failed_attempts >= MAX_PIN_ATTEMPTS {
            return (
                StatusCode::TOO_MANY_REQUESTS,
                Json(serde_json::json!({"ok": false, "error": "too_many_attempts"})),
            )
                .into_response();
        }
        if !constant_time_eq(submitted.as_bytes(), active.pin.as_bytes()) {
            active.failed_attempts += 1;
            return (
                StatusCode::UNAUTHORIZED,
                Json(serde_json::json!({"ok": false, "error": "invalid_pin"})),
            )
                .into_response();
        }
    }

    let status = st.node.status().await;
    let ticket = match st.node.share_current_ticket().await {
        Ok(t) => Some(t),
        Err(_) => status.ticket.filter(|t| !t.is_empty()),
    };
    match ticket {
        Some(ticket) => {
            Json(serde_json::json!({"ok": true, "ticket": ticket, "doc_id": status.doc_id}))
                .into_response()
        }
        None => (
            StatusCode::CONFLICT,
            Json(serde_json::json!({"ok": false, "error": "not_paired"})),
        )
            .into_response(),
    }
}

pub async fn join_via_pin_exchange(
    node: &Arc<IrohNode>,
    host: &str,
    port: u16,
    pin: &str,
) -> Result<String> {
    let url = format!("http://{}:{}/pair/exchange", host.trim(), port);
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .build()?;
    let resp = client
        .post(&url)
        .json(&serde_json::json!({ "pin": pin.trim() }))
        .send()
        .await
        .with_context(|| format!("connect to pairing peer at {url}"))?;
    let status = resp.status();
    let body: serde_json::Value = resp.json().await.context("parse peer exchange response")?;
    if !status.is_success() || !body.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) {
        let err = body
            .get("error")
            .and_then(|v| v.as_str())
            .unwrap_or("pin_exchange_failed");
        return Err(anyhow!("{err}"));
    }
    let ticket = body
        .get("ticket")
        .and_then(|v| v.as_str())
        .ok_or_else(|| anyhow!("peer response missing ticket"))?;
    node.join_pairing(ticket).await
}

impl PairingManager {
    pub fn new(node: Arc<IrohNode>, device_name: String) -> Arc<Self> {
        let name = if device_name.trim().is_empty() {
            "Madeira".to_string()
        } else {
            device_name.trim().to_string()
        };
        Arc::new(Self {
            node,
            device_name: name,
            pin_state: Arc::new(Mutex::new(None)),
            beacon_pair_port: Arc::new(RwLock::new(None)),
            responder_task: Mutex::new(None),
        })
    }

    pub async fn spawn_discovery_responder(self: &Arc<Self>) {
        let mgr = self.clone();
        let handle = tokio::spawn(async move {
            let bind_addr = SocketAddr::from((Ipv4Addr::UNSPECIFIED, DISCOVERY_PORT));
            let Ok(sock) = UdpSocket::bind(bind_addr).await else {
                warn!(port = DISCOVERY_PORT, "UDP discovery port busy; responder skipped");
                return;
            };
            let _ = sock.set_broadcast(true);
            let mut buf = [0u8; 1024];
            loop {
                let Ok((len, peer_addr)) = sock.recv_from(&mut buf).await else {
                    continue;
                };
                let Ok(msg) = serde_json::from_slice::<BeaconMessage>(&buf[..len]) else {
                    continue;
                };
                if msg.kind != "discover" {
                    continue;
                }
                let st = mgr.node.status().await;
                if !st.paired {
                    continue;
                }
                let active_port = *mgr.beacon_pair_port.read().await;
                let reply = BeaconMessage {
                    kind: "announce".to_string(),
                    name: mgr.device_name.clone(),
                    pair_port: active_port.unwrap_or(DEFAULT_PAIR_PORT),
                    mode: st.mode,
                    node_id: st.node_id,
                    pin_active: active_port.is_some(),
                };
                if let Ok(encoded) = serde_json::to_vec(&reply) {
                    let _ = sock.send_to(&encoded, peer_addr).await;
                }
            }
        });
        *self.responder_task.lock().await = Some(handle);
    }

    pub async fn discover_peers(&self) -> Result<Vec<DiscoveredPeer>> {
        let sock = UdpSocket::bind("0.0.0.0:0").await?;
        sock.set_broadcast(true)?;
        let probe = serde_json::to_vec(&serde_json::json!({ "type": "discover" }))?;
        let target = SocketAddr::from((Ipv4Addr::BROADCAST, DISCOVERY_PORT));
        let _ = sock.send_to(&probe, target).await;

        let self_id = self.node.node_id().to_string();
        let mut peers: HashMap<String, DiscoveredPeer> = HashMap::new();
        let mut buf = [0u8; 2048];
        let deadline = Instant::now() + Duration::from_millis(1200);

        while Instant::now() < deadline {
            let remaining = deadline.saturating_duration_since(Instant::now());
            match tokio::time::timeout(remaining, sock.recv_from(&mut buf)).await {
                Ok(Ok((len, src))) => {
                    if let Ok(msg) = serde_json::from_slice::<BeaconMessage>(&buf[..len]) {
                        if msg.kind == "announce" && !msg.node_id.is_empty() && msg.node_id != self_id
                        {
                            peers.insert(
                                msg.node_id.clone(),
                                DiscoveredPeer {
                                    name: msg.name,
                                    host: src.ip().to_string(),
                                    pair_port: msg.pair_port,
                                    mode: msg.mode,
                                    node_id: msg.node_id,
                                    pin_active: msg.pin_active,
                                },
                            );
                        }
                    }
                }
                _ => break,
            }
        }
        let mut list: Vec<DiscoveredPeer> = peers.into_values().collect();
        list.sort_by(|a, b| b.pin_active.cmp(&a.pin_active).then(a.name.cmp(&b.name)));
        Ok(list)
    }

    pub async fn open_pin_pairing(
        self: &Arc<Self>,
        fixed_pin: Option<String>,
        preferred_port: u16,
        ttl: Option<Duration>,
    ) -> Result<PinSessionInfo> {
        self.close_pin_pairing().await;

        let pin = match fixed_pin {
            Some(p) => p,
            None => generate_pin()?,
        };
        let listener =
            match TcpListener::bind(SocketAddr::from((Ipv4Addr::UNSPECIFIED, preferred_port))).await
            {
                Ok(l) => l,
                Err(_) => TcpListener::bind(SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0))).await?,
            };
        let bound_port = listener.local_addr()?.port();
        let expires_at = ttl.map(|d| Instant::now() + d);

        let http_state = PinHttpState {
            node: self.node.clone(),
            pin_state: self.pin_state.clone(),
        };
        let app = Router::new()
            .route("/pair/exchange", post(handle_pin_exchange))
            .with_state(http_state);

        let beacon_port_ref = self.beacon_pair_port.clone();
        let pin_state_ref = self.pin_state.clone();
        let task = tokio::spawn(async move {
            let server = axum::serve(listener, app);
            if let Some(dur) = ttl {
                let _ = tokio::time::timeout(dur, server).await;
                *beacon_port_ref.write().await = None;
                *pin_state_ref.lock().await = None;
            } else {
                let _ = server.await;
            }
        });

        *self.beacon_pair_port.write().await = Some(bound_port);
        *self.pin_state.lock().await = Some(ActivePinState {
            pin: pin.clone(),
            expires_at,
            failed_attempts: 0,
            window_start: Instant::now(),
            task: Some(task),
        });

        Ok(PinSessionInfo {
            active: true,
            pin,
            port: bound_port,
            hosts: detect_lan_ipv4(),
            expires_in_s: ttl.map(|d| d.as_secs()).unwrap_or(0),
        })
    }

    pub async fn close_pin_pairing(&self) {
        *self.beacon_pair_port.write().await = None;
        if let Some(mut st) = self.pin_state.lock().await.take() {
            if let Some(handle) = st.task.take() {
                handle.abort();
            }
        }
    }

    pub async fn shutdown(&self) {
        self.close_pin_pairing().await;
        if let Some(handle) = self.responder_task.lock().await.take() {
            handle.abort();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use iroh::RelayMode;

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn pin_exchange_rejects_wrong_pin_and_pairs_on_valid_pin() -> Result<()> {
        let host_dir = tempfile::tempdir()?;
        let client_dir = tempfile::tempdir()?;

        let host = IrohNode::start_with_relay(
            host_dir.path().to_path_buf(),
            true,
            0,
            RelayMode::Disabled,
        )
        .await?;
        let (_doc_id, _ticket) = host.create_pairing().await?;
        let mgr = PairingManager::new(host.clone(), "Madeira-Test".to_string());
        let info = mgr
            .open_pin_pairing(Some("246810".to_string()), 0, Some(Duration::from_secs(30)))
            .await?;

        let client = IrohNode::start_with_relay(
            client_dir.path().to_path_buf(),
            false,
            0,
            RelayMode::Disabled,
        )
        .await?;

        assert!(join_via_pin_exchange(&client, "127.0.0.1", info.port, "000000")
            .await
            .is_err());

        let joined_doc = join_via_pin_exchange(&client, "127.0.0.1", info.port, "246810").await?;
        assert!(!joined_doc.is_empty());
        assert!(client.status().await.paired);

        mgr.shutdown().await;
        client.shutdown().await;
        host.shutdown().await;
        Ok(())
    }
}
