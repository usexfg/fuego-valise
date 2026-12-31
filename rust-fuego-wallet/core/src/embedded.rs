//! The wallet service inside the app process: one running instance at a time,
//! each on its own tokio runtime so that nothing of it outlives `stop`.

use crate::server::{self, AppState};
use crate::supervisor::{
    self, LocalConfig, Mode, NodeStatus, Stopped, Supervisor, DEFAULT_P2P_PORT, DEFAULT_RPC_PORT,
};
use crate::wallet_slot::WalletSlot;
use serde::Deserialize;
use serde_json::{json, Value};
use std::net::{Ipv4Addr, SocketAddr, TcpStream};
use std::path::PathBuf;
use std::sync::{mpsc, Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};
use tokio::net::TcpListener;
use tokio::runtime::Runtime;
use tokio::sync::watch;
use tokio::task::JoinHandle;

const RUNTIME_SHUTDOWN: Duration = Duration::from_millis(500);

#[derive(Deserialize)]
struct Config {
    #[serde(default)]
    data_dir: Option<PathBuf>,
    mode: Mode,
    #[serde(default)]
    remote_host: Option<String>,
    #[serde(default)]
    remote_port: Option<u16>,
    #[serde(default)]
    testnet: bool,
    #[serde(default)]
    fuegod_path: Option<PathBuf>,
    #[serde(default)]
    rpc_port: Option<u16>,
    #[serde(default)]
    p2p_port: Option<u16>,
}

struct Service {
    runtime: Runtime,
    state: Arc<AppState>,
    token: Arc<str>,
    port: u16,
    /// `None` after a rebind that failed.
    server: Option<JoinHandle<()>>,
    stop: watch::Sender<bool>,
    /// Delivered by the supervisor's own thread, which a busy wallet cannot stall.
    node: mpsc::Receiver<Stopped>,
}

enum Instance {
    Idle,
    Running(Box<Service>),
    Stopping(Arc<NodeStatus>),
}

static INSTANCE: Mutex<Instance> = Mutex::new(Instance::Idle);

fn instance() -> MutexGuard<'static, Instance> {
    INSTANCE.lock().unwrap_or_else(|e| e.into_inner())
}

fn failure(error: impl std::fmt::Display) -> Value {
    json!({ "ok": false, "error": error.to_string() })
}

fn started(port: u16, token: &str) -> Value {
    json!({ "ok": true, "port": port, "token": token })
}

fn new_token() -> Result<String, String> {
    use rand::RngCore;
    let mut bytes = [0u8; 32];
    rand::rngs::OsRng
        .try_fill_bytes(&mut bytes)
        .map_err(|_| "no random source".to_string())?;
    Ok(hex::encode(bytes))
}

fn is_plain_host(host: &str) -> bool {
    !host.is_empty()
        && !host
            .chars()
            .any(|c| c.is_whitespace() || matches!(c, '/' | '\\' | '@' | '?' | '#'))
}

pub fn start(config_json: &str) -> Value {
    // Keeps a logger the host already installed.
    let _ = env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("warn"))
        .try_init();
    let mut instance = instance();
    match *instance {
        Instance::Idle => {}
        Instance::Running(_) => return failure("already running"),
        Instance::Stopping(_) => return failure("still stopping"),
    }
    match launch(config_json) {
        Ok(service) => {
            let reply = started(service.port, &service.token);
            *instance = Instance::Running(Box::new(service));
            reply
        }
        Err(error) => failure(error),
    }
}

fn launch(config_json: &str) -> Result<Service, String> {
    // Parse errors can quote the input, so they are not passed on.
    let config: Config =
        serde_json::from_str(config_json).map_err(|_| "invalid config".to_string())?;
    if config.mode == Mode::Local && cfg!(any(target_os = "android", target_os = "ios")) {
        return Err("phones use a remote node".into());
    }
    let remote = match config.mode {
        Mode::Local => None,
        Mode::Remote => {
            let host = config.remote_host.clone().filter(|h| is_plain_host(h));
            let host = host.ok_or("remote_host is missing or not a host name")?;
            Some((host, config.remote_port.ok_or("remote_port is missing")?))
        }
    };
    let data_dir = config
        .data_dir
        .clone()
        .filter(|d| !d.as_os_str().is_empty())
        .unwrap_or_else(crate::default_wallet_dir);
    std::fs::create_dir_all(&data_dir)
        .map_err(|e| format!("data directory unusable ({})", e.kind()))?;

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("walletd")
        .enable_all()
        .build()
        .map_err(|e| format!("runtime ({})", e.kind()))?;
    let listener = runtime
        .block_on(bind(0))
        .map_err(|e| format!("listen ({})", e.kind()))?;
    let port = listener
        .local_addr()
        .map_err(|e| format!("listen ({})", e.kind()))?
        .port();
    let token: Arc<str> = new_token()?.into();

    let supervisor = remote.is_none().then(|| {
        Supervisor::prepare(
            LocalConfig {
                data_dir: data_dir.join("fuegod"),
                rpc_port: config.rpc_port.unwrap_or(DEFAULT_RPC_PORT),
                p2p_port: config.p2p_port.unwrap_or(DEFAULT_P2P_PORT),
                testnet: config.testnet,
                binary: config.fuegod_path.clone(),
                stable_after: supervisor::STABLE_AFTER,
            },
            &[port, crate::swapd::SWAPD_RPC_PORT],
        )
    });
    let (daemon_url, daemon_port) = match (&supervisor, &remote) {
        (Some(s), _) => (crate::fuegod::rpc_url(s.rpc_port()), s.rpc_port()),
        (None, Some((host, port))) => (format!("http://{}:{}", host, port), *port),
        (None, None) => return Err("no node".into()),
    };
    let status = Arc::new(NodeStatus::new(config.mode, daemon_port));
    let slot = Arc::new(WalletSlot::new(data_dir, &daemon_url, config.testnet));
    runtime.block_on(slot.open_legacy());

    let (stop, stopping) = watch::channel(false);
    let remote_url = remote.is_some().then(|| daemon_url.clone());
    let node = supervise(supervisor, remote_url, Arc::clone(&status), stopping)
        .map_err(|e| format!("supervisor thread ({})", e.kind()))?;
    let state = Arc::new(AppState {
        slot,
        fuegod_url: daemon_url,
        auth_token: Some(Arc::clone(&token)),
        node: status,
    });
    let server = Some(serve(&runtime, Arc::clone(&state), listener));
    Ok(Service {
        runtime,
        state,
        token,
        port,
        server,
        stop,
        node,
    })
}

fn supervise(
    supervisor: Option<Supervisor>,
    remote_url: Option<String>,
    status: Arc<NodeStatus>,
    stopping: watch::Receiver<bool>,
) -> std::io::Result<mpsc::Receiver<Stopped>> {
    let runtime = single_threaded()?;
    let (done, stopped) = mpsc::channel();
    std::thread::Builder::new()
        .name("walletd-node".into())
        .spawn(move || {
            let outcome = runtime.block_on(async {
                if let Some(supervisor) = supervisor {
                    return supervisor.run(status, stopping).await;
                }
                if let Some(url) = remote_url {
                    supervisor::watch_remote(url, status, stopping).await;
                }
                Stopped::without_node()
            });
            // Nobody is waiting any more: still ask the node to stop.
            if let Err(unsent) = done.send(outcome) {
                runtime.block_on(unsent.0.stop_within(Duration::ZERO));
            }
        })?;
    Ok(stopped)
}

fn single_threaded() -> std::io::Result<Runtime> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
}

async fn bind(port: u16) -> std::io::Result<TcpListener> {
    TcpListener::bind((Ipv4Addr::LOCALHOST, port)).await
}

fn serve(runtime: &Runtime, state: Arc<AppState>, listener: TcpListener) -> JoinHandle<()> {
    runtime.spawn(async move {
        if let Err(e) = server::run_server(state, listener, std::future::pending()).await {
            log::error!("{}", e);
        }
    })
}

fn accepts(port: u16) -> bool {
    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    TcpStream::connect_timeout(&address, Duration::from_millis(200)).is_ok()
}

pub fn status() -> Value {
    let (node, port) = match &*instance() {
        Instance::Idle => {
            return json!({ "ok": false, "error": "not running", "listening": false })
        }
        Instance::Running(s) => (Arc::clone(&s.state.node), Some(s.port)),
        Instance::Stopping(node) => (Arc::clone(node), None),
    };
    let (phase, report) = node.report(true);
    json!({
        "ok": true,
        "contract": 1,
        "phase": phase,
        "node": report,
        "listening": port.is_some_and(accepts),
    })
}

/// Replaces the listener, on the same port when it is free.
pub fn relisten() -> Value {
    let mut instance = instance();
    let Instance::Running(service) = &mut *instance else {
        return failure("not running");
    };
    let old = service.server.take();
    let port = service.port;
    let listener = service.runtime.block_on(async {
        if let Some(old) = old {
            old.abort();
            let _ = old.await;
        }
        match bind(port).await {
            Ok(listener) => Ok(listener),
            Err(_) => bind(0).await,
        }
    });
    let listener = match listener {
        Ok(listener) => listener,
        Err(e) => return failure(format!("listen ({})", e.kind())),
    };
    let Ok(address) = listener.local_addr() else {
        return failure("listen");
    };
    service.port = address.port();
    service.server = Some(serve(
        &service.runtime,
        Arc::clone(&service.state),
        listener,
    ));
    started(service.port, &service.token)
}

/// Closes the wallet and the listener and asks fuegod to stop, waiting at most
/// `wait` for it. fuegod is never forced here.
pub fn stop(wait: Duration) -> Value {
    let service = {
        let mut instance = instance();
        match std::mem::replace(&mut *instance, Instance::Idle) {
            Instance::Running(service) => {
                *instance = Instance::Stopping(Arc::clone(&service.state.node));
                service
            }
            other => {
                let idle = matches!(other, Instance::Idle);
                *instance = other;
                return if idle {
                    json!({ "ok": true, "node_stopped": true })
                } else {
                    failure("still stopping")
                };
            }
        }
    };
    let Service {
        runtime,
        state,
        server,
        stop,
        node,
        ..
    } = *service;
    let deadline = Instant::now() + wait;
    state.node.set_stopping();
    if let Some(server) = server {
        server.abort();
    }
    let _ = stop.send(true);
    // The wallet closes on its own runtime and is only ever waited for with
    // a limit, so a long scan cannot hold this call.
    let (closed, wallet_closed) = mpsc::channel();
    let slot = Arc::clone(&state.slot);
    runtime.spawn(async move {
        slot.close().await;
        let _ = closed.send(());
    });
    let remaining = || deadline.saturating_duration_since(Instant::now());
    let node_stopped = match (node.recv_timeout(remaining()), single_threaded()) {
        (Ok(stopped), Ok(waiter)) => waiter.block_on(stopped.stop_within(remaining())),
        _ => false,
    };
    let _ = wallet_closed.recv_timeout(remaining());
    drop(state);
    runtime.shutdown_timeout(RUNTIME_SHUTDOWN);
    *instance() = Instance::Idle;
    json!({ "ok": true, "node_stopped": node_stopped })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};

    fn get(port: u16, path: &str) -> String {
        let mut stream = TcpStream::connect((Ipv4Addr::LOCALHOST, port)).unwrap();
        write!(
            stream,
            "GET {} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            path
        )
        .unwrap();
        let mut reply = String::new();
        let _ = stream.read_to_string(&mut reply);
        reply
    }

    static TURN: Mutex<()> = Mutex::new(());

    #[test]
    fn stop_returns_on_time_with_the_wallet_locked_and_every_worker_busy() {
        let _turn = TURN.lock().unwrap_or_else(|e| e.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let config = json!({
            "data_dir": dir.path(), "mode": "remote",
            "remote_host": "127.0.0.1", "remote_port": 1,
        });
        assert_eq!(start(&config.to_string())["ok"], true);
        let (slot, workers) = match &*instance() {
            Instance::Running(s) => (Arc::clone(&s.state.slot), s.runtime.handle().clone()),
            _ => unreachable!(),
        };
        let (held, is_held) = mpsc::channel();
        std::thread::spawn(move || {
            let _lock = slot.hold_for_test();
            held.send(()).unwrap();
            std::thread::sleep(Duration::from_secs(6));
        });
        is_held.recv().unwrap();
        for _ in 0..2 {
            workers.spawn(async { std::thread::sleep(Duration::from_secs(6)) });
        }
        std::thread::sleep(Duration::from_millis(200));
        let (done, stopped) = mpsc::channel();
        std::thread::spawn(move || done.send(stop(Duration::from_secs(1))));
        let limit = Duration::from_secs(1) + RUNTIME_SHUTDOWN + Duration::from_millis(500);
        let reply = stopped.recv_timeout(limit).expect("stop overran its wait");
        assert_eq!(reply["node_stopped"], true);
    }

    #[test]
    fn a_panic_in_a_handler_leaves_the_service_running() {
        let _turn = TURN.lock().unwrap_or_else(|e| e.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let config = json!({
            "data_dir": dir.path(), "mode": "remote",
            "remote_host": "127.0.0.1", "remote_port": 1,
        });
        let reply = start(&config.to_string());
        let port = reply["port"].as_u64().unwrap() as u16;
        assert_eq!(get(port, "/test_panic"), "");
        assert!(get(port, "/health").starts_with("HTTP/1.1 200"));
        assert_eq!(status()["listening"], true);
        assert_eq!(stop(Duration::from_secs(2))["ok"], true);
    }
}
