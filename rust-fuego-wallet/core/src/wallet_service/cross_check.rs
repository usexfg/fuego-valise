//! Hearth figures checked against more than one node.
//!
//! Consensus lets a transaction take less than it earns and refuses one that takes
//! more. A node that understates a figure therefore costs the user money, and one
//! that overstates it only gets the transaction refused. The highest answer is safe
//! as long as one node asked is honest. No request carries the user's amounts.

use super::{amm_swap_net_output, isqrt128, unix_now, WalletService, COIN, HEAT_MINT_PREMIUM_BPS};
use crate::daemon::DaemonClient;
use fuego_sdk::notes::{SMALLEST_HEAT_NOTE, SMALLEST_XFG_NOTE};
use fuego_sdk::transaction_builder::MAINNET_V11_HEIGHT;
use serde::Serialize;
use std::future::Future;
use std::net::{IpAddr, SocketAddr};
use std::time::Duration;
use tokio::task::JoinSet;

/// fuego-suite CryptoNoteConfig.h SEED_NODES and SEED_NODES_TESTNET, on the RPC port.
const MAINNET_CHECK_NODES: [&str; 4] = [
    "207.244.247.64:18180",
    "195.88.57.158:18180",
    "80.89.228.157:18180",
    "216.145.84.248:18180",
];
const TESTNET_CHECK_NODES: [&str; 4] = [
    "207.244.247.64:28280",
    "195.88.57.158:28280",
    "80.89.228.157:28280",
    "216.145.84.248:28280",
];

/// Fifteen missed blocks: the node is stuck or still syncing.
const STALE_NODE_SECS: u64 = 2 * 60 * 60;
const CHECK_TIMEOUT: Duration = Duration::from_secs(5);

pub fn default_check_nodes(testnet: bool) -> Vec<String> {
    let nodes = if testnet { TESTNET_CHECK_NODES } else { MAINNET_CHECK_NODES };
    nodes.iter().map(|node| node.to_string()).collect()
}

fn consent_to_single_node(single_node: bool, accepted: bool) -> Result<(), String> {
    if single_node && !accepted {
        return Err("no other node answered to check the figure; confirm it again".into());
    }
    Ok(())
}

/// (reserve_xfg, reserve_heat, total_lp_shares, spot)
pub(super) type Pool = (u64, u64, u64, u64);

/// What each node answered, the wallet's own node first.
pub(super) struct NodeAnswers<T> {
    answers: Vec<T>,
    other_nodes: usize,
    single_node: bool,
}

impl<T> NodeAnswers<T> {
    pub(super) fn accepted(self, accept_single_node: bool) -> Result<Self, String> {
        consent_to_single_node(self.single_node, accept_single_node).map(|()| self)
    }

    /// An estimate of a payout, which comes in whole notes.
    fn estimate_in_notes(&self, amount: u64, smallest_note: u64) -> HearthEstimate {
        self.estimate(amount - amount % smallest_note)
    }

    fn estimate(&self, amount: u64) -> HearthEstimate {
        HearthEstimate { amount, other_nodes: self.other_nodes, single_node: self.single_node }
    }

    /// The most valuable result any answer supports, or why the own node's has none.
    pub(super) fn best<U, K: Ord>(
        &self,
        compute: impl Fn(&T) -> Result<U, String>,
        worth: impl Fn(&U) -> K,
    ) -> Result<U, String> {
        let mut results: Vec<_> = self.answers.iter().map(compute).collect();
        let own = results.remove(0);
        let own_error = own.as_ref().err().cloned().unwrap_or_default();
        results.into_iter().chain([own]).flatten().max_by_key(worth).ok_or(own_error)
    }
}

#[derive(Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HearthEstimate {
    pub amount: u64,
    /// Nodes other than the wallet's own that answered.
    pub other_nodes: usize,
    /// The figure rests on one remote node's word.
    pub single_node: bool,
}

/// What the user agreed to before sending.
#[derive(Clone, Copy, Debug)]
pub struct Confirmed {
    pub minimum: u64,
    pub accept_single_node: bool,
}

impl HearthEstimate {
    /// The amount to declare, or why the user has to look again first.
    pub(super) fn accepted(&self, confirmed: Confirmed) -> Result<u64, String> {
        if confirmed.minimum == 0 {
            return Err("the confirmed minimum must be > 0".into());
        }
        consent_to_single_node(self.single_node, confirmed.accept_single_node)?;
        if self.amount < confirmed.minimum {
            return Err(format!(
                "the figure fell from the {} you confirmed to {} (atomic units); check it again",
                confirmed.minimum, self.amount
            ));
        }
        Ok(self.amount)
    }
}

/// ammMintLpShares (AmmPool.cpp).
fn shares_earned(
    xfg: u64,
    heat: u64,
    (reserve_xfg, reserve_heat, total_shares, _spot): &Pool,
) -> Result<u64, String> {
    let shares = if *total_shares == 0 {
        isqrt128(xfg as u128 * heat as u128).saturating_sub(1000)
    } else {
        if *reserve_xfg == 0 || *reserve_heat == 0 {
            return Err("pool has shares but empty reserves".into());
        }
        let earned = |amount: u64, reserve: u64| {
            let shares = amount as u128 * *total_shares as u128 / reserve as u128;
            u64::try_from(shares).unwrap_or(u64::MAX)
        };
        earned(xfg, *reserve_xfg).min(earned(heat, *reserve_heat))
    };
    if shares == 0 {
        return Err("the amounts are too small to earn a share".into());
    }
    Ok(shares)
}

/// The swap's output, with the reserves it was priced on.
fn swap_priced_on(sells_xfg: bool, input: u64, pool: &Pool) -> (u64, u64, u64) {
    let &(reserve_xfg, reserve_heat, ..) = pool;
    let (reserve_in, reserve_out) =
        if sells_xfg { (reserve_xfg, reserve_heat) } else { (reserve_heat, reserve_xfg) };
    (amm_swap_net_output(input, reserve_in, reserve_out), reserve_xfg, reserve_heat)
}

/// ammGetWithdrawalAmounts (AmmPool.cpp).
fn withdrawn_from(lp_shares: u64, pool: &Pool) -> Result<(u64, u64), String> {
    let &(reserve_xfg, reserve_heat, total_lp_shares, _spot) = pool;
    if lp_shares > total_lp_shares {
        return Err("shares exceed the pool's share supply".into());
    }
    let share_of =
        |reserve: u64| (lp_shares as u128 * reserve as u128 / total_lp_shares as u128) as u64;
    Ok((share_of(reserve_xfg), share_of(reserve_heat)))
}

/// HeatMintEngine::validateMint: the burn's value less the premium's.
fn heat_minted(xfg_burned: u64, price: u64) -> Result<u64, String> {
    if price == 0 {
        return Err("no oracle price available".into());
    }
    let premium_xfg = xfg_burned as u128 * HEAT_MINT_PREMIUM_BPS as u128 / 10_000;
    let value = |xfg: u128| xfg * price as u128 / COIN as u128;
    Ok(u64::try_from(value(xfg_burned as u128) - value(premium_xfg)).unwrap_or(u64::MAX))
}

fn withdrawal_worth((xfg, heat): &(u64, u64)) -> u128 {
    *xfg as u128 * *heat as u128
}

/// Only a literal loopback address counts: a name could resolve differently for the
/// check and for the connection.
fn is_local(host_port: &str) -> bool {
    let host = host_port.rsplit_once(':').map_or(host_port, |(host, _)| host);
    host == "localhost"
        || host.trim_matches(['[', ']']).parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback())
}

async fn addresses(host_port: &str) -> Vec<SocketAddr> {
    tokio::net::lookup_host(host_port).await.map(Iterator::collect).unwrap_or_default()
}

/// Whether the node follows the current chain, by its own account.
async fn is_current(node: &DaemonClient, testnet: bool) -> Result<bool, String> {
    let info = node.get_info().await?;
    let stuck = info.last_block_timestamp.saturating_add(STALE_NODE_SECS) < unix_now();
    let missed_v11 =
        !testnet && info.height > MAINNET_V11_HEIGHT && info.block_major_version < 11;
    Ok(!stuck && !missed_v11)
}

impl WalletService {
    pub fn with_check_nodes(mut self, check_nodes: Vec<String>) -> Self {
        self.check_nodes = check_nodes;
        self
    }

    /// Asks the wallet's node and, when that node is remote, every check node.
    async fn ask_nodes<T, Reply>(
        &self,
        question: impl Fn(DaemonClient) -> Reply + Copy + Send + 'static,
    ) -> Result<NodeAnswers<T>, String>
    where
        T: Send + 'static,
        Reply: Future<Output = Result<T, String>> + Send,
    {
        let mut answers = vec![question(self.daemon.clone()).await?];
        let own_host = self.daemon.base_url.split_once("://").map_or("", |(_, rest)| rest);
        if is_local(own_host) {
            return Ok(NodeAnswers { answers, other_nodes: 0, single_node: false });
        }

        let own_addresses = addresses(own_host).await;
        let testnet = self.testnet;
        let mut checks = JoinSet::new();
        for host_port in self.check_nodes.clone() {
            let own_addresses = own_addresses.clone();
            checks.spawn(tokio::time::timeout(CHECK_TIMEOUT, async move {
                let node = DaemonClient::for_cross_check(&format!("http://{host_port}"));
                let (answer, current, reached) = tokio::join!(
                    question(node.clone()),
                    is_current(&node, testnet),
                    addresses(&host_port),
                );
                let is_own_node = reached.iter().any(|address| own_addresses.contains(address));
                current?.then_some((answer?, is_own_node)).ok_or("not on the current chain".to_string())
            }));
        }
        let mut other_nodes = 0;
        while let Some(check) = checks.join_next().await {
            if let Ok(Ok(Ok((answer, is_own_node)))) = check {
                answers.push(answer);
                other_nodes += usize::from(!is_own_node);
            }
        }
        Ok(NodeAnswers { answers, other_nodes, single_node: other_nodes == 0 })
    }

    async fn pool_answers(&self) -> Result<NodeAnswers<Pool>, String> {
        self.ask_nodes(|node| async move { node.amm_pool_full().await }).await
    }

    pub async fn estimate_lp_shares(&self, xfg: u64, heat: u64) -> Result<HearthEstimate, String> {
        if xfg == 0 || heat == 0 {
            return Err("both xfg_amount and heat_amount must be > 0".into());
        }
        let pools = self.pool_answers().await?;
        Ok(pools.estimate(pools.best(|pool| shares_earned(xfg, heat, pool), |shares| *shares)?))
    }

    /// HEAT consensus allows for burning `xfg_burned`. The value of one coin is the
    /// oracle price itself; the pool spot price is not what a mint is checked against.
    pub async fn estimate_minted_heat(&self, xfg_burned: u64) -> Result<HearthEstimate, String> {
        if xfg_burned == 0 {
            return Err("xfg_burned must be > 0".into());
        }
        let prices = self
            .ask_nodes(|node| async move { Ok(node.amm_quote(COIN, 0).await?.mint_output) })
            .await?;
        let heat = prices.best(|price| heat_minted(xfg_burned, *price), |heat| *heat)?;
        Ok(prices.estimate_in_notes(heat, SMALLEST_HEAT_NOTE))
    }

    pub async fn estimate_swap(&self, sells_xfg: bool, input: u64) -> Result<HearthEstimate, String> {
        let pools = self.pool_answers().await?;
        let (output, ..) =
            pools.best(|pool| Ok(swap_priced_on(sells_xfg, input, pool)), |(output, ..)| *output)?;
        let smallest_note = if sells_xfg { SMALLEST_HEAT_NOTE } else { SMALLEST_XFG_NOTE };
        Ok(pools.estimate_in_notes(output, smallest_note))
    }

    /// The XFG side of what `lp_shares` withdraw, before the network fee.
    pub async fn estimate_withdrawal(&self, lp_shares: u64) -> Result<HearthEstimate, String> {
        if lp_shares == 0 {
            return Err("shares must be > 0".into());
        }
        let pools = self.pool_answers().await?;
        let (xfg, _heat) = pools.best(|pool| withdrawn_from(lp_shares, pool), withdrawal_worth)?;
        Ok(pools.estimate_in_notes(xfg, SMALLEST_XFG_NOTE))
    }

    /// The best output any pool answer gives, with that pool's reserves.
    pub(super) async fn best_swap(
        &self,
        sells_xfg: bool,
        input: u64,
        accept_single_node: bool,
    ) -> Result<(u64, u64, u64), String> {
        self.pool_answers()
            .await?
            .accepted(accept_single_node)?
            .best(|pool| Ok(swap_priced_on(sells_xfg, input, pool)), |(output, ..)| *output)
    }

    pub(super) async fn best_withdrawal(
        &self,
        lp_shares: u64,
        accept_single_node: bool,
    ) -> Result<(u64, u64), String> {
        self.pool_answers()
            .await?
            .accepted(accept_single_node)?
            .best(|pool| withdrawn_from(lp_shares, pool), withdrawal_worth)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mock_fuegod::MockFuegod;
    use serde_json::json;

    #[derive(Clone, Copy)]
    struct Node {
        total_shares: u64,
        price: u64,
        block_age_secs: u64,
        height: u64,
        version: u8,
    }

    const HONEST: Node = Node {
        total_shares: 2_828 * COIN,
        price: COIN / 8,
        block_age_secs: 60,
        height: MAINNET_V11_HEIGHT + 100,
        version: 11,
    };

    /// 800 XFG and 100 HEAT are a tenth of the pool; 1,000 XFG mints 125 HEAT less 1%.
    const HONEST_SHARES: u64 = 2_828 * COIN / 10;
    const HONEST_HEAT: u64 = 1_237_500_000;

    async fn serve(node: Node) -> MockFuegod {
        MockFuegod::start(move |target, body| match target {
            "/getinfo" => Some(json!({
                "height": node.height, "difficulty": 1, "tx_count": 0, "tx_pool_size": 0,
                "incoming_connections_count": 0, "outgoing_connections_count": 0,
                "last_block_timestamp": unix_now() - node.block_age_secs,
                "last_block_reward": 0, "top_block_hash": "",
                "block_major_version": node.version, "status": "OK", "version": ""
            })),
            "/amm_pool_info" => Some(json!({
                "status": "OK", "reserve_xfg": 8_000 * COIN, "reserve_heat": 1_000 * COIN,
                "total_lp_shares": node.total_shares, "spot_price": 1
            })),
            "/amm_quote" => Some(json!({
                "status": "OK", "expected_output": 0, "price_impact_bps": 0, "fee": 0,
                "mint_output": (body["input_amount"].as_u64()? as u128 * node.price as u128
                    / COIN as u128) as u64
            })),
            _ => None,
        })
        .await
    }

    /// The same mock under an address that is not literally loopback.
    fn remote(node: &MockFuegod) -> String {
        node.url.replace("127.0.0.1", "0.0.0.0")
    }

    fn host_port(node: &MockFuegod) -> String {
        node.url.trim_start_matches("http://").to_string()
    }

    fn wallet(url: &str, check_nodes: Vec<String>) -> (WalletService, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let service =
            WalletService::new([7u8; 32], url, dir.path().to_path_buf(), false).unwrap();
        (service.with_check_nodes(check_nodes), dir)
    }

    async fn estimates(url: &str, check_nodes: Vec<String>) -> (HearthEstimate, HearthEstimate) {
        let (wallet, _dir) = wallet(url, check_nodes);
        (
            wallet.estimate_lp_shares(800 * COIN, 100 * COIN).await.unwrap(),
            wallet.estimate_minted_heat(1_000 * COIN).await.unwrap(),
        )
    }

    const LIAR: Node = Node { total_shares: HONEST.total_shares / 2, price: HONEST.price / 2, ..HONEST };

    #[tokio::test]
    async fn one_honest_node_defeats_every_node_that_understates() {
        let (own, second_liar, honest) = (serve(LIAR).await, serve(LIAR).await, serve(HONEST).await);
        let checks = vec![host_port(&second_liar), host_port(&honest)];
        let (shares, heat) = estimates(&remote(&own), checks).await;
        assert_eq!(
            shares,
            HearthEstimate { amount: HONEST_SHARES, other_nodes: 2, single_node: false }
        );
        assert_eq!(heat.amount, HONEST_HEAT);
    }

    #[tokio::test]
    async fn a_remote_node_nobody_confirms_is_reported() {
        let own = serve(LIAR).await;
        let (shares, heat) = estimates(&remote(&own), vec!["127.0.0.1:1".into()]).await;
        assert!(shares.single_node && heat.single_node);
        assert_eq!(shares.amount, HONEST_SHARES / 2);
    }

    #[tokio::test]
    async fn a_local_node_needs_no_other() {
        let (own, other) = (serve(HONEST).await, serve(HONEST).await);
        let (shares, _) = estimates(&own.url, vec![host_port(&other)]).await;
        assert_eq!(
            shares,
            HearthEstimate { amount: HONEST_SHARES, other_nodes: 0, single_node: false }
        );
        assert!(other.requests().is_empty());
    }

    #[tokio::test]
    async fn nodes_off_the_current_chain_do_not_count() {
        let own = serve(HONEST).await;
        let stuck = Node { block_age_secs: STALE_NODE_SECS + 60, total_shares: u64::MAX, ..HONEST };
        let not_upgraded = Node { version: 10, total_shares: u64::MAX, ..HONEST };
        for off_chain in [stuck, not_upgraded] {
            let node = serve(off_chain).await;
            let (shares, _) = estimates(&remote(&own), vec![host_port(&node)]).await;
            assert_eq!(shares.amount, HONEST_SHARES);
            assert!(shares.single_node);
        }
    }

    #[tokio::test]
    async fn a_node_does_not_confirm_itself() {
        let own = serve(HONEST).await;
        let own_again = remote(&own).trim_start_matches("http://").to_string();
        let (shares, _) = estimates(&remote(&own), vec![own_again]).await;
        assert!(shares.single_node);
    }

    #[tokio::test]
    async fn no_node_learns_the_users_amounts() {
        let (own, other) = (serve(HONEST).await, serve(HONEST).await);
        estimates(&remote(&own), vec![host_port(&other)]).await;
        for request in own.requests().into_iter().chain(other.requests()) {
            let expected = match request.target.as_str() {
                "/getinfo" => json!(""),
                "/amm_quote" => json!({ "input_amount": COIN, "direction": 0 }),
                _ => json!({}),
            };
            assert_eq!(request.body, expected, "{}", request.target);
        }
    }

    #[tokio::test]
    async fn swaps_and_withdrawals_take_the_highest_pool_too() {
        let honest = serve(HONEST).await;
        let poor = MockFuegod::start(|target, _| {
            (target == "/amm_pool_info").then(|| json!({
                "status": "OK", "reserve_xfg": 8_000 * COIN, "reserve_heat": 500 * COIN,
                "total_lp_shares": 2_828 * COIN, "spot_price": 1
            }))
        })
        .await;
        let (wallet, _dir) = wallet(&remote(&poor), vec![host_port(&honest)]);
        assert_eq!(wallet.estimate_swap(true, 10 * COIN).await.unwrap().amount, 12_300_000);
        assert_eq!(wallet.priced_swap(0, 10 * COIN, 1, false).await.unwrap(), 12_200_000);
        assert_eq!(
            wallet.estimate_withdrawal(HONEST_SHARES).await.unwrap(),
            HearthEstimate { amount: 800 * COIN, other_nodes: 1, single_node: false }
        );
        assert_eq!(
            wallet.lp_remove_payout(HONEST_SHARES, 1, 1, false).await.unwrap(),
            (800 * COIN * 99 / 100, 100 * COIN * 99 / 100)
        );
    }

    #[tokio::test]
    async fn swaps_and_withdrawals_need_consent_to_a_single_node() {
        let own = serve(HONEST).await;
        let (wallet, _dir) = wallet(&remote(&own), vec![]);
        assert!(wallet.priced_swap(0, 10 * COIN, 1, false).await.unwrap_err().contains("no other node"));
        assert!(wallet.priced_swap(0, 10 * COIN, 1, true).await.is_ok());
        let withdraw = |accept| wallet.lp_remove_payout(HONEST_SHARES, 1, 1, accept);
        assert!(withdraw(false).await.unwrap_err().contains("no other node"));
        assert!(withdraw(true).await.is_ok());
    }

    #[tokio::test]
    async fn an_oversized_reply_is_ignored() {
        let own = serve(HONEST).await;
        let flood = MockFuegod::start(|_, _| Some(json!({ "status": "x".repeat(70_000) }))).await;
        let node = DaemonClient::for_cross_check(&flood.url);
        assert_eq!(node.amm_pool_full().await.unwrap_err(), "daemon reply is too large");
        let (shares, _) = estimates(&remote(&own), vec![host_port(&flood)]).await;
        assert_eq!(shares.amount, HONEST_SHARES);
    }

    #[tokio::test]
    async fn a_check_node_cannot_send_the_wallet_elsewhere() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let target = serve(HONEST).await;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let redirector = format!("http://{}", listener.local_addr().unwrap());
        let location = format!("{}/amm_pool_info", target.url);
        tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let _ = stream.read(&mut [0u8; 4096]).await;
            let reply = format!(
                "HTTP/1.1 307 Temporary Redirect\r\nLocation: {location}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            );
            let _ = stream.write_all(reply.as_bytes()).await;
        });
        assert!(DaemonClient::for_cross_check(&redirector).amm_pool_full().await.is_err());
        assert!(target.requests().is_empty());
    }

    #[test]
    fn sending_needs_the_confirmed_figure_and_consent_to_a_single_node() {
        let checked = HearthEstimate { amount: 100, other_nodes: 1, single_node: false };
        let unchecked = HearthEstimate { amount: 100, other_nodes: 0, single_node: true };
        let confirmed = |minimum, accept_single_node| Confirmed { minimum, accept_single_node };
        assert_eq!(checked.accepted(confirmed(100, false)), Ok(100));
        assert!(checked.accepted(confirmed(101, true)).unwrap_err().contains("check it again"));
        assert!(checked.accepted(confirmed(0, true)).is_err());
        assert!(unchecked.accepted(confirmed(100, false)).unwrap_err().contains("no other node"));
        assert_eq!(unchecked.accepted(confirmed(100, true)), Ok(100));
    }

    #[test]
    fn only_a_literal_loopback_address_is_local() {
        for local in ["127.0.0.1:18180", "localhost:18180", "[::1]:18180"] {
            assert!(is_local(local), "{local}");
        }
        for remote in ["127.0.0.1.example.org:18180", "207.244.247.64:18180", "0.0.0.0:18180", ""] {
            assert!(!is_local(remote), "{remote}");
        }
    }

    #[test]
    fn mint_and_share_figures_follow_consensus_rounding() {
        assert_eq!(heat_minted(12_345_678_901, 1_234_567), Ok(1_508_915_209));
        assert_eq!(shares_earned(999, 124, &(8_000, 1_000, 2_828, 0)), Ok(350));
        assert_eq!(shares_earned(8_000, 1_000, &(1, 1, u64::MAX, 0)), Ok(u64::MAX));
    }
}
