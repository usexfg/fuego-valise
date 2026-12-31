//! Owns fuegod for the life of walletd and publishes what `/health` reports.

use crate::fuegod::{self, Node, NodeProcess, NodeRecord, Orphan};
use serde::Serialize;
use std::fs::File;
use std::net::{Ipv4Addr, SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::watch;

pub const STOP_GRACE: Duration = Duration::from_secs(120);
pub const DEFAULT_RPC_PORT: u16 = 18180;
pub const DEFAULT_P2P_PORT: u16 = 10808;
pub const STABLE_AFTER: Duration = Duration::from_secs(600);
const BACKOFF_SECS: [u64; 6] = [1, 2, 5, 15, 30, 60];
const POLL_EVERY: Duration = Duration::from_secs(1);
const REMOTE_POLL_EVERY: Duration = Duration::from_secs(5);
const MISSED_POLLS_BEFORE_UNRESPONSIVE: u32 = 3;
const PORT_SEARCH_SPAN: u16 = 20;

const PID_FILE: &str = "walletd-node.json";
const LOCK_FILE: &str = "walletd-node.lock";

const MISSING: &str = "fuegod is missing from this install";

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Phase {
    Starting,
    Loading,
    Syncing,
    Ready,
    Degraded,
    Stopping,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    Local,
    Remote,
}

#[derive(Clone, Debug)]
struct State {
    phase: Phase,
    running: bool,
    height: u64,
    network_height: u64,
    peers: u64,
    restarts: u64,
    consecutive_failures: u64,
    last_error: Option<String>,
    retry_at: Option<Instant>,
}

/// `last_error` only ever holds messages written here, never daemon output,
/// so no path, address or token can reach it.
pub struct NodeStatus {
    mode: Mode,
    rpc_port: u16,
    state: Mutex<State>,
}

#[derive(Serialize)]
pub struct NodeReport {
    pub mode: Mode,
    pub rpc_port: u16,
    pub running: bool,
    pub height: u64,
    pub network_height: u64,
    pub peers: u64,
    pub restarts: u64,
    pub consecutive_failures: u64,
    pub last_error: Option<String>,
    pub next_retry_secs: Option<u64>,
}

impl NodeStatus {
    pub fn new(mode: Mode, rpc_port: u16) -> Self {
        Self {
            mode,
            rpc_port,
            state: Mutex::new(State {
                phase: Phase::Starting,
                running: false,
                height: 0,
                network_height: 0,
                peers: 0,
                restarts: 0,
                consecutive_failures: 0,
                last_error: None,
                retry_at: None,
            }),
        }
    }

    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// `Stopping` is final: later updates cannot leave it.
    fn update(&self, change: impl FnOnce(&mut State)) {
        let mut state = self.state();
        let stopping = state.phase == Phase::Stopping;
        change(&mut state);
        if stopping {
            state.phase = Phase::Stopping;
        }
    }

    pub fn set_stopping(&self) {
        self.update(|s| {
            s.phase = Phase::Stopping;
            s.retry_at = None;
        });
    }

    pub fn answers(&self) -> bool {
        matches!(self.state().phase, Phase::Syncing | Phase::Ready)
    }

    pub fn report(&self, authorized: bool) -> (Phase, NodeReport) {
        let state = self.state().clone();
        let next_retry_secs = state.retry_at.map(|at| {
            at.saturating_duration_since(Instant::now())
                .as_secs_f64()
                .ceil() as u64
        });
        let report = NodeReport {
            mode: self.mode,
            rpc_port: self.rpc_port,
            running: state.running,
            height: state.height,
            network_height: state.network_height,
            peers: state.peers,
            restarts: state.restarts,
            consecutive_failures: state.consecutive_failures,
            last_error: state.last_error.filter(|_| authorized),
            next_retry_secs,
        };
        (state.phase, report)
    }

    fn answered(&self, heights: Heights) {
        self.update(|s| {
            s.height = heights.local;
            s.network_height = heights.network;
            s.peers = heights.peers;
            // Without a peer the network height is unknown, not reached.
            s.phase = if heights.peers == 0 || heights.local < heights.network {
                Phase::Syncing
            } else {
                Phase::Ready
            };
            s.running = true;
            s.last_error = None;
            s.retry_at = None;
        });
    }

    /// `restarts` counts every attempt to bring fuegod up that failed: a missing
    /// binary, a spawn error, or a process that ended.
    fn failed_attempt(&self) {
        self.update(|s| {
            s.restarts += 1;
            s.consecutive_failures += 1;
        });
    }

    fn stable(&self) {
        self.update(|s| s.consecutive_failures = 0);
    }

    fn degraded(&self, error: String, retry_in: Duration) {
        log::warn!("{}; retrying in {}s", error, retry_in.as_secs());
        self.update(|s| {
            s.phase = Phase::Degraded;
            s.running = false;
            s.peers = 0;
            s.last_error = Some(error);
            s.retry_at = Some(Instant::now() + retry_in);
        });
    }
}

#[derive(Clone, Copy)]
struct Heights {
    local: u64,
    network: u64,
    peers: u64,
}

struct Info {
    heights: Heights,
    testnet: Option<bool>,
}

fn http_client() -> reqwest::Client {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(3))
        .no_proxy()
        .build()
        .unwrap_or_default()
}

async fn get_info(client: &reqwest::Client, url: &str) -> Option<Info> {
    let response = client.get(format!("{}/getinfo", url)).send().await.ok()?;
    if !response.status().is_success() {
        return None;
    }
    let body: serde_json::Value = response.json().await.ok()?;
    let local = body["height"].as_u64().unwrap_or(0);
    let observed = body["last_known_block_index"]
        .as_u64()
        .map_or(0, |i| i + 1);
    Some(Info {
        heights: Heights {
            local,
            network: observed.max(local),
            peers: ["outgoing_connections_count", "incoming_connections_count"]
                .iter()
                .filter_map(|key| body[*key].as_u64())
                .sum(),
        },
        testnet: body["network"].as_str().map(|n| n == "testnet"),
    })
}

/// Sleeps, returning true if a stop was requested first.
async fn stopped_within(stop: &mut watch::Receiver<bool>, wait: Duration) -> bool {
    tokio::select! {
        _ = stop.wait_for(|s| *s) => true,
        _ = tokio::time::sleep(wait) => false,
    }
}

pub async fn watch_remote(url: String, status: Arc<NodeStatus>, mut stop: watch::Receiver<bool>) {
    let client = http_client();
    loop {
        match get_info(&client, &url).await {
            Some(info) => status.answered(info.heights),
            None => status.degraded("remote node is not answering".into(), REMOTE_POLL_EVERY),
        }
        if stopped_within(&mut stop, REMOTE_POLL_EVERY).await {
            return;
        }
    }
}

struct Backoff {
    failures: usize,
    stable_after: Duration,
}

impl Backoff {
    fn next(&mut self, ran_for: Duration) -> Duration {
        if ran_for >= self.stable_after {
            self.failures = 0;
        }
        let wait = BACKOFF_SECS[self.failures.min(BACKOFF_SECS.len() - 1)];
        self.failures += 1;
        Duration::from_secs(wait)
    }
}

fn port_is_free(port: u16) -> bool {
    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    // A listener on 0.0.0.0 does not stop a loopback bind on every platform.
    TcpStream::connect_timeout(&address, Duration::from_millis(200)).is_err()
        && TcpListener::bind(address).is_ok()
}

/// `wanted`, or the next free port above it. Falls back to `wanted` when the
/// whole span is taken, so the failure shows up as a node that cannot start.
fn free_port(wanted: u16, avoid: &[u16]) -> u16 {
    (wanted..=wanted.saturating_add(PORT_SEARCH_SPAN))
        .find(|p| !avoid.contains(p) && port_is_free(*p))
        .unwrap_or(wanted)
}

fn lock_data_dir(data_dir: &Path) -> Option<File> {
    std::fs::create_dir_all(data_dir).ok()?;
    let file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(data_dir.join(LOCK_FILE))
        .ok()?;
    file.try_lock().ok()?;
    Some(file)
}

fn read_record(data_dir: &Path) -> Option<NodeRecord> {
    let raw = std::fs::read(data_dir.join(PID_FILE)).ok()?;
    let record: NodeRecord = serde_json::from_slice(&raw).ok()?;
    (fuegod::identify(record.process.pid).as_ref() == Some(&record.process)).then_some(record)
}

fn write_record(data_dir: &Path, node: &Node) {
    let Some(process) = fuegod::identify(node.pid()) else {
        return;
    };
    let record = NodeRecord {
        process,
        rpc_port: node.rpc_port,
        testnet: node.testnet,
    };
    let path = data_dir.join(PID_FILE);
    let partial = path.with_extension("tmp");
    let written = serde_json::to_vec(&record)
        .map_err(std::io::Error::from)
        .and_then(|bytes| std::fs::write(&partial, bytes))
        .and_then(|()| std::fs::rename(&partial, &path));
    if let Err(e) = written {
        log::warn!("could not write the node pid file: {}", e.kind());
    }
}

enum LeftOver {
    Absent,
    Node(Node),
    Unsure(&'static str),
}

fn find_left_over(config: &LocalConfig) -> LeftOver {
    let data_dir = config.data_dir.as_path();
    let orphan = match read_record(data_dir) {
        Some(record) => Orphan::Found(record),
        None => match config.binary() {
            Ok(binary) => fuegod::find_orphan(data_dir, &binary),
            Err(_) => Orphan::Absent,
        },
    };
    match orphan {
        Orphan::Absent => LeftOver::Absent,
        Orphan::Unsure(reason) => LeftOver::Unsure(reason),
        Orphan::Found(record) => LeftOver::Node(Node {
            process: NodeProcess::Adopted(record.process),
            rpc_port: record.rpc_port,
            testnet: record.testnet,
        }),
    }
}

pub struct LocalConfig {
    pub data_dir: PathBuf,
    pub rpc_port: u16,
    pub p2p_port: u16,
    pub testnet: bool,
    /// An exact path to fuegod; `None` searches the bundle and `PATH`.
    pub binary: Option<PathBuf>,
    /// How long a node must run for earlier failures to stop counting.
    pub stable_after: Duration,
}

impl LocalConfig {
    fn binary(&self) -> Result<PathBuf, String> {
        match &self.binary {
            Some(path) if path.is_file() => Ok(path.clone()),
            Some(_) => Err(MISSING.to_string()),
            None => crate::release::find_fuegod().map_err(|e| {
                log::warn!("{}", e);
                MISSING.to_string()
            }),
        }
    }
}

/// What is left once supervision ends: the node, still running, and the lock on
/// its data directory. The caller decides how long to wait for it.
pub struct Stopped {
    node: Option<Node>,
    lock: Option<File>,
    data_dir: PathBuf,
}

impl Stopped {
    pub fn without_node() -> Self {
        Self {
            node: None,
            lock: None,
            data_dir: PathBuf::new(),
        }
    }

    /// Waits up to 120s and then forces the node: for a process about to exit.
    pub async fn stop_and_force(mut self) {
        if let Some(node) = self.node.as_mut() {
            node.stop(STOP_GRACE).await;
        }
        self.forget_stopped_node();
    }

    /// Asks the node to stop and never forces it. Returns whether it ended
    /// within `wait`; if not, the pid file lets the next start adopt it.
    pub async fn stop_within(mut self, wait: Duration) -> bool {
        if let Some(node) = self.node.as_mut() {
            if !node.stop_politely(wait).await {
                if let Some(node) = self.node.take() {
                    node.reap_in_background();
                }
                return false;
            }
        }
        self.forget_stopped_node();
        true
    }

    fn forget_stopped_node(&mut self) {
        if self.lock.is_some() {
            let _ = std::fs::remove_file(self.data_dir.join(PID_FILE));
        }
    }
}

enum Outcome {
    Stop,
    Exited { reason: String, answered: bool },
    WrongNetwork,
}

pub struct Supervisor {
    config: LocalConfig,
    lock: Option<File>,
    node: Option<Node>,
    /// A left over node that cannot be adopted and must stop first.
    unwanted: Option<Node>,
    index_quarantined: bool,
}

impl Supervisor {
    /// Takes the data directory, finds a node to adopt and settles the RPC port,
    /// which stays fixed for the life of this walletd. `config.rpc_port` is the
    /// wanted port on entry and `rpc_port()` the chosen one.
    pub fn prepare(mut config: LocalConfig, reserved: &[u16]) -> Self {
        let lock = lock_data_dir(&config.data_dir);
        let mut node = None;
        let mut unwanted = None;
        if lock.is_some() {
            if let LeftOver::Node(found) = find_left_over(&config) {
                if found.testnet == config.testnet {
                    node = Some(found);
                } else {
                    unwanted = Some(found);
                }
            }
        }
        config.rpc_port = match (&node, &unwanted) {
            (Some(adopted), _) => adopted.rpc_port,
            (None, Some(old)) if old.rpc_port == config.rpc_port => config.rpc_port,
            _ => free_port(config.rpc_port, reserved),
        };
        Self {
            config,
            lock,
            node,
            unwanted,
            index_quarantined: false,
        }
    }

    pub fn rpc_port(&self) -> u16 {
        self.config.rpc_port
    }

    /// Runs until `stop` turns true.
    pub async fn run(
        mut self,
        status: Arc<NodeStatus>,
        mut stop: watch::Receiver<bool>,
    ) -> Stopped {
        self.supervise(&status, &mut stop).await;
        status.set_stopping();
        Stopped {
            node: self.node.take().or_else(|| self.unwanted.take()),
            lock: self.lock.take(),
            data_dir: self.config.data_dir,
        }
    }

    async fn supervise(&mut self, status: &NodeStatus, stop: &mut watch::Receiver<bool>) {
        let mut backoff = Backoff {
            failures: 0,
            stable_after: self.config.stable_after,
        };
        while self.lock.is_none() {
            let wait = backoff.next(Duration::ZERO);
            status.degraded("another fuego_walletd is managing this node".into(), wait);
            if stopped_within(stop, wait).await {
                return;
            }
            self.lock = lock_data_dir(&self.config.data_dir);
        }
        if !self.stop_unwanted(stop).await {
            return;
        }
        if let Some(node) = &self.node {
            self.adopted(node, status);
        }

        let client = http_client();
        while !*stop.borrow() {
            if self.node.is_none() {
                // Looked for again each time: a node must never be started
                // beside another one on the same data.
                let next = match find_left_over(&self.config) {
                    LeftOver::Absent => self.start_node(status),
                    LeftOver::Unsure(reason) => Err(reason.to_string()),
                    LeftOver::Node(found)
                        if found.testnet == self.config.testnet
                            && found.rpc_port == self.config.rpc_port =>
                    {
                        self.adopted(&found, status);
                        Ok(found)
                    }
                    LeftOver::Node(found) => {
                        self.unwanted = Some(found);
                        if self.stop_unwanted(stop).await {
                            continue;
                        }
                        break;
                    }
                };
                match next {
                    Ok(node) => self.node = Some(node),
                    Err(error) => {
                        let wait = backoff.next(Duration::ZERO);
                        status.failed_attempt();
                        status.degraded(error, wait);
                        if stopped_within(stop, wait).await {
                            break;
                        }
                        continue;
                    }
                }
            }
            let Some(node) = self.node.as_mut() else {
                continue;
            };
            let started = Instant::now();
            let stable_after = self.config.stable_after;
            match Self::observe(node, &client, status, stop, stable_after).await {
                Outcome::Stop => break,
                Outcome::WrongNetwork => {
                    log::warn!("the adopted fuegod serves another network; replacing it");
                    tokio::select! {
                        _ = stop.wait_for(|s| *s) => break,
                        _ = node.stop(STOP_GRACE) => {}
                    }
                    self.node = None;
                }
                Outcome::Exited { reason, answered } => {
                    // Let the drain threads deliver the last lines.
                    tokio::time::sleep(Duration::from_millis(200)).await;
                    let ran_for = started.elapsed();
                    if ran_for >= stable_after {
                        self.index_quarantined = false;
                        status.stable();
                    }
                    let adopted = node.is_adopted();
                    self.node = None;
                    // It may have been stopping already when it was adopted.
                    if adopted {
                        continue;
                    }
                    let storage_error =
                        !answered && fuegod::output_has_storage_error(&self.config.data_dir);
                    status.failed_attempt();
                    if storage_error
                        && !self.index_quarantined
                        && fuegod::quarantine_blockindexes(
                            &self.config.data_dir,
                            self.config.testnet,
                        )
                    {
                        self.index_quarantined = true;
                        continue;
                    }
                    let error = if storage_error {
                        "fuegod could not read its chain data".to_string()
                    } else {
                        format!("fuegod stopped ({})", reason)
                    };
                    let wait = backoff.next(ran_for);
                    status.degraded(error, wait);
                    if stopped_within(stop, wait).await {
                        break;
                    }
                }
            }
        }
    }

    fn adopted(&self, node: &Node, status: &NodeStatus) {
        log::info!("adopting the running fuegod, pid {}", node.pid());
        write_record(&self.config.data_dir, node);
        status.update(|s| {
            s.running = true;
            s.phase = Phase::Loading;
            s.retry_at = None;
        });
    }

    /// Returns false when walletd was asked to stop while waiting.
    async fn stop_unwanted(&mut self, stop: &mut watch::Receiver<bool>) -> bool {
        if let Some(old) = self.unwanted.as_mut() {
            log::info!("stopping a left over fuegod that does not fit this session");
            tokio::select! {
                _ = stop.wait_for(|s| *s) => return false,
                _ = old.stop(STOP_GRACE) => {}
            }
            self.unwanted = None;
        }
        true
    }

    fn start_node(&mut self, status: &NodeStatus) -> Result<Node, String> {
        let binary = self.config.binary()?;
        let p2p_port = free_port(self.config.p2p_port, &[self.config.rpc_port]);
        let node = fuegod::spawn(&fuegod::SpawnArgs {
            binary: &binary,
            data_dir: &self.config.data_dir,
            rpc_port: self.config.rpc_port,
            p2p_port: (p2p_port != DEFAULT_P2P_PORT).then_some(p2p_port),
            testnet: self.config.testnet,
        })
        .map_err(|e| format!("fuegod could not be started ({})", e.kind()))?;
        write_record(&self.config.data_dir, &node);
        status.update(|s| {
            s.phase = Phase::Loading;
            s.running = true;
            s.retry_at = None;
        });
        Ok(node)
    }

    /// Follows one node process. A node that is slow to answer is never killed.
    async fn observe(
        node: &mut Node,
        client: &reqwest::Client,
        status: &NodeStatus,
        stop: &mut watch::Receiver<bool>,
        stable_after: Duration,
    ) -> Outcome {
        let url = node.rpc_url();
        let mut answered = false;
        let mut missed = 0;
        let started = Instant::now();
        loop {
            if started.elapsed() >= stable_after {
                status.stable();
            }
            if let Some(reason) = node.exit_reason() {
                return Outcome::Exited { reason, answered };
            }
            let info = tokio::select! {
                _ = stop.wait_for(|s| *s) => return Outcome::Stop,
                info = get_info(client, &url) => info,
            };
            match info {
                Some(info) if node.is_adopted() && info.testnet == Some(!node.testnet) => {
                    return Outcome::WrongNetwork
                }
                // A reply only counts while our process is still the one running.
                Some(info) if node.exit_reason().is_none() => {
                    answered = true;
                    missed = 0;
                    status.answered(info.heights);
                }
                Some(_) => {}
                None => {
                    missed += 1;
                    if missed == MISSED_POLLS_BEFORE_UNRESPONSIVE {
                        status.update(|s| s.phase = Phase::Loading);
                    }
                }
            }
            if stopped_within(stop, POLL_EVERY).await {
                return Outcome::Stop;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn waits_grow_to_a_minute_and_reset_after_a_stable_run() {
        let mut backoff = Backoff {
            failures: 0,
            stable_after: STABLE_AFTER,
        };
        let waits: Vec<u64> = (0..7)
            .map(|_| backoff.next(Duration::from_secs(599)).as_secs())
            .collect();
        assert_eq!(waits, [1, 2, 5, 15, 30, 60, 60]);
        assert_eq!(backoff.next(STABLE_AFTER).as_secs(), 1);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn failures_before_a_stable_run_stop_counting_but_restarts_do_not() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("short-lived-node");
        std::fs::write(&script, "#!/bin/sh\nsleep 3\n").unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
        let config = LocalConfig {
            data_dir: dir.path().join("data"),
            rpc_port: 39900,
            p2p_port: 39930,
            testnet: false,
            binary: Some(script),
            stable_after: Duration::from_secs(2),
        };
        let status = Arc::new(NodeStatus::new(Mode::Local, 39900));
        let (stop, stopping) = watch::channel(false);
        let run = tokio::spawn(Supervisor::prepare(config, &[]).run(status.clone(), stopping));
        let deadline = Instant::now() + Duration::from_secs(20);
        while status.report(true).1.restarts < 2 {
            assert!(Instant::now() < deadline);
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        assert_eq!(status.report(true).1.consecutive_failures, 1);
        stop.send(true).unwrap();
        run.await.unwrap().stop_within(Duration::from_secs(5)).await;
    }

    #[test]
    fn stopping_is_final_and_errors_need_authorization() {
        let status = NodeStatus::new(Mode::Local, 1);
        status.degraded(MISSING.into(), Duration::from_secs(5));
        assert_eq!(status.report(true).1.last_error.as_deref(), Some(MISSING));
        assert_eq!(status.report(false).1.last_error, None);
        status.set_stopping();
        status.answered(Heights {
            local: 1,
            network: 1,
            peers: 1,
        });
        assert_eq!(status.report(false).0, Phase::Stopping);
    }
}
