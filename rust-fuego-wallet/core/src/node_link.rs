//! Which fuegod the wallet talks to, and how that node is doing.
//!
//! One background task watches the node. Everything else reads its last finding, so
//! nothing waits on a node that does not answer. When a remote node stops being
//! usable, the wallet moves to the next one it was given.

use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, RwLock};
use std::time::Duration;

use serde::Serialize;
use tokio::sync::watch;

use crate::daemon::{DaemonClient, DaemonInfo};
use crate::fuegod::LocalNodeState;
use crate::wallet_service::{unix_now, STALE_NODE_SECS};

const WATCH_INTERVAL: Duration = Duration::from_secs(10);
const RETRY_INTERVAL: Duration = Duration::from_secs(3);
/// One lost answer is not a dead node.
const FAILURES_BEFORE_SWITCH: u32 = 2;
const ROUNDS_BEFORE_RETURN: u32 = 6;

#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum NodeState {
    /// No answer yet since walletd started.
    #[default]
    Starting,
    /// Answers, but refuses wallet calls until it has the chain.
    Syncing,
    Ready,
    Unreachable,
    WrongNetwork,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NodeStatus {
    pub state: NodeState,
    pub height: u64,
    pub target_height: u64,
    pub peers: u64,
    pub failure: Option<String>,
    #[serde(skip)]
    last_block_timestamp: u64,
}

impl NodeStatus {
    pub fn answers(&self) -> bool {
        matches!(self.state, NodeState::Ready | NodeState::Syncing)
    }

    fn unreachable(failure: String) -> Self {
        Self { state: NodeState::Unreachable, failure: Some(failure), ..Self::default() }
    }

    fn follows_the_chain(&self) -> bool {
        self.state == NodeState::Ready
            && self.last_block_timestamp.saturating_add(STALE_NODE_SECS) >= unix_now()
    }
}

struct Inner {
    /// The node the user chose, then the ones to move to, in order.
    nodes: Vec<String>,
    current: AtomicUsize,
    testnet: bool,
    status: watch::Sender<NodeStatus>,
    local: RwLock<Option<watch::Receiver<LocalNodeState>>>,
}

#[derive(Clone)]
pub struct NodeLink(Arc<Inner>);

impl From<&str> for NodeLink {
    fn from(url: &str) -> Self {
        Self::new(vec![url.to_string()], false)
    }
}

impl From<&String> for NodeLink {
    fn from(url: &String) -> Self {
        url.as_str().into()
    }
}

impl NodeLink {
    pub fn new(nodes: Vec<String>, testnet: bool) -> Self {
        assert!(!nodes.is_empty(), "a wallet needs a node");
        let nodes = nodes.iter().map(|url| url.trim_end_matches('/').to_string()).collect();
        Self(Arc::new(Inner {
            nodes,
            current: AtomicUsize::new(0),
            testnet,
            status: watch::channel(NodeStatus::default()).0,
            local: RwLock::new(None),
        }))
    }

    /// Reports why the embedded fuegod is down in place of a refused connection.
    pub fn with_local_node(self, state: watch::Receiver<LocalNodeState>) -> Self {
        *self.0.local.write().unwrap() = Some(state);
        self
    }

    pub fn url(&self) -> String {
        self.0.nodes[self.0.current.load(Ordering::Relaxed)].clone()
    }

    pub fn host_port(&self) -> String {
        let url = self.url();
        url.split_once("://").map_or(url.clone(), |(_, rest)| rest.to_string())
    }

    pub fn uses_fallback(&self) -> bool {
        self.0.current.load(Ordering::Relaxed) != 0
    }

    pub fn status(&self) -> NodeStatus {
        self.0.status.borrow().clone()
    }

    /// Returns when the node reports another height or state, or after `longest`.
    pub async fn wait_for_news(&self, longest: Duration) {
        let mut status = self.0.status.subscribe();
        let _ = tokio::time::timeout(longest, status.changed()).await;
    }

    /// Never returns.
    pub async fn watch(self) {
        let mut round = WatchRound::default();
        loop {
            self.watch_once(&mut round).await;
            let settled = matches!(self.status().state, NodeState::Ready);
            tokio::time::sleep(if settled { WATCH_INTERVAL } else { RETRY_INTERVAL }).await;
        }
    }

    async fn watch_once(&self, round: &mut WatchRound) {
        let current = self.0.current.load(Ordering::Relaxed);
        let mut found = self.probe(current).await;
        round.failures = if found.follows_the_chain() { 0 } else { round.failures + 1 };
        round.since_return_check += 1;

        if round.failures >= FAILURES_BEFORE_SWITCH && self.0.nodes.len() > 1 {
            if let Some((node, status)) = self.first_usable_except(current).await {
                self.move_to(node);
                *round = WatchRound::default();
                found = status;
            }
        } else if current != 0 && round.since_return_check >= ROUNDS_BEFORE_RETURN {
            round.since_return_check = 0;
            let chosen = self.probe(0).await;
            if chosen.follows_the_chain() {
                self.move_to(0);
                found = chosen;
            }
        }
        self.publish(found);
    }

    async fn first_usable_except(&self, current: usize) -> Option<(usize, NodeStatus)> {
        let mut probes = tokio::task::JoinSet::new();
        for node in (0..self.0.nodes.len()).filter(|node| *node != current) {
            let link = self.clone();
            probes.spawn(async move { (node, link.probe(node).await) });
        }
        let mut found = HashMap::new();
        while let Some(probe) = probes.join_next().await {
            if let Ok((node, status)) = probe {
                found.insert(node, status);
            }
        }
        found.into_iter().filter(|(_, status)| status.follows_the_chain()).min_by_key(|(node, _)| *node)
    }

    fn move_to(&self, node: usize) {
        log::warn!("moving from node {} to {}", self.host_port(), self.0.nodes[node]);
        self.0.current.store(node, Ordering::Relaxed);
    }

    fn publish(&self, mut found: NodeStatus) {
        if !found.answers() {
            let local = self.0.local.read().unwrap().as_ref().map(|state| state.borrow().clone());
            if let Some(local) = local {
                let is_starting = local.failure.is_none() && self.status().state == NodeState::Starting;
                found.state = if is_starting { NodeState::Starting } else { found.state };
                found.failure = local.failure.map(|failure| format!("fuegod {failure}")).or(found.failure);
            }
        }
        self.0.status.send_if_modified(|status| {
            let is_news = *status != found;
            *status = found;
            is_news
        });
    }

    async fn probe(&self, node: usize) -> NodeStatus {
        let client = DaemonClient::for_cross_check(&self.0.nodes[node]);
        let info = match client.get_info().await {
            Ok(info) => info,
            Err(e) => return NodeStatus::unreachable(e),
        };
        let wallet_calls = client.get_block_hash(0).await.map(|_| ());
        self.judge(&info, wallet_calls)
    }

    fn judge(&self, info: &DaemonInfo, wallet_calls: Result<(), String>) -> NodeStatus {
        let expected = if self.0.testnet { "testnet" } else { "mainnet" };
        let (state, failure) = match wallet_calls {
            _ if !info.network.is_empty() && info.network != expected => {
                (NodeState::WrongNetwork, Some(format!("the node is on {}, not {expected}", info.network)))
            }
            Ok(()) => (NodeState::Ready, None),
            Err(e) if e.contains("busy") => (NodeState::Syncing, None),
            Err(e) => (NodeState::Unreachable, Some(e)),
        };
        NodeStatus {
            state,
            height: info.height,
            target_height: info.height.max(info.last_known_block_index.saturating_add(1)),
            peers: info.incoming_connections_count.saturating_add(info.outgoing_connections_count),
            failure,
            last_block_timestamp: info.last_block_timestamp,
        }
    }
}

#[derive(Default)]
struct WatchRound {
    failures: u32,
    since_return_check: u32,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mock_fuegod::MockFuegod;
    use serde_json::{json, Value};
    use std::sync::atomic::AtomicU64;

    const DOWN: u64 = 0;
    const BUSY: u64 = 1;
    const UP: u64 = 2;

    async fn node(network: &'static str, block_age: u64, condition: Arc<AtomicU64>) -> MockFuegod {
        MockFuegod::start(move |target, _| -> Option<Value> {
            let condition = condition.load(Ordering::Relaxed);
            match target {
                _ if condition == DOWN => None,
                "/getinfo" => Some(json!({
                    "height": 100, "difficulty": 1, "tx_count": 0, "tx_pool_size": 0,
                    "incoming_connections_count": 1, "outgoing_connections_count": 2,
                    "last_block_timestamp": unix_now() - block_age, "last_block_reward": 0,
                    "last_known_block_index": 149, "top_block_hash": "", "network": network,
                    "status": "OK", "version": "1",
                })),
                "/json_rpc" if condition == BUSY => {
                    Some(json!({ "error": { "code": -9, "message": "Core is busy" } }))
                }
                "/json_rpc" => Some(json!({ "result": "00" })),
                _ => None,
            }
        })
        .await
    }

    async fn healthy() -> MockFuegod {
        node("mainnet", 60, Arc::new(AtomicU64::new(UP))).await
    }

    async fn after_rounds(link: &NodeLink, rounds: u32) -> NodeStatus {
        let mut round = WatchRound::default();
        for _ in 0..rounds {
            link.watch_once(&mut round).await;
        }
        link.status()
    }

    #[tokio::test]
    async fn a_node_still_fetching_the_chain_is_syncing_not_ready() {
        let busy = node("mainnet", 60, Arc::new(AtomicU64::new(BUSY))).await;
        let status = after_rounds(&busy.url.as_str().into(), 1).await;
        assert_eq!(status.state, NodeState::Syncing);
        assert_eq!((status.height, status.target_height, status.peers), (100, 150, 3));
    }

    #[tokio::test]
    async fn a_dead_node_is_replaced_and_taken_back_when_it_recovers() {
        let condition = Arc::new(AtomicU64::new(DOWN));
        let chosen = node("mainnet", 60, condition.clone()).await;
        let spare = healthy().await;
        let link = NodeLink::new(vec![chosen.url.clone(), spare.url.clone()], false);
        let mut round = WatchRound::default();

        link.watch_once(&mut round).await;
        assert_eq!(link.url(), chosen.url, "one lost answer does not move the wallet");
        link.watch_once(&mut round).await;
        assert_eq!(link.url(), spare.url);
        assert_eq!(link.status().state, NodeState::Ready);

        condition.store(UP, Ordering::Relaxed);
        for _ in 0..ROUNDS_BEFORE_RETURN {
            link.watch_once(&mut round).await;
        }
        assert_eq!(link.url(), chosen.url);
    }

    #[tokio::test]
    async fn the_wallet_never_moves_to_a_node_that_is_stuck_busy_or_on_another_network() {
        let up = || Arc::new(AtomicU64::new(UP));
        let stuck = node("mainnet", STALE_NODE_SECS + 60, up()).await;
        let other_network = node("testnet", 60, up()).await;
        let busy = node("mainnet", 60, Arc::new(AtomicU64::new(BUSY))).await;
        let nodes = ["http://127.0.0.1:1", &stuck.url, &other_network.url, &busy.url];
        let link = NodeLink::new(nodes.map(String::from).to_vec(), false);
        let status = after_rounds(&link, 4).await;
        assert_eq!(link.url(), "http://127.0.0.1:1");
        assert_eq!(status.state, NodeState::Unreachable);

        let direct = after_rounds(&other_network.url.as_str().into(), 1).await;
        assert_eq!(direct.state, NodeState::WrongNetwork);
    }

    #[tokio::test]
    async fn the_embedded_nodes_own_error_is_reported() {
        let (local, state) = watch::channel(LocalNodeState::default());
        let link = NodeLink::from("http://127.0.0.1:1").with_local_node(state);
        assert_eq!(after_rounds(&link, 1).await.state, NodeState::Starting);
        local.send_modify(|s| s.failure = Some("stopped (exit status: 1): disk full".into()));
        let status = after_rounds(&link, 1).await;
        assert_eq!(status.state, NodeState::Unreachable);
        assert!(status.failure.unwrap().contains("disk full"));
    }

    #[tokio::test]
    async fn a_new_block_wakes_whoever_waits_for_news() {
        let up = healthy().await;
        let link = NodeLink::from(up.url.as_str());
        let waiter = link.clone();
        let waited = tokio::spawn(async move { waiter.wait_for_news(Duration::from_secs(20)).await });
        tokio::time::sleep(Duration::from_millis(100)).await;
        after_rounds(&link, 1).await;
        tokio::time::timeout(Duration::from_secs(2), waited).await.expect("woken").unwrap();
    }
}
