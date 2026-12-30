mod cross_check;
mod heat_notes;
mod limit_orders;
mod reorg;
mod unmined;
pub use limit_orders::parse_order_price;

use crate::amm::{amm_swap_net_output, swap_exceeds_price_band};
use crate::daemon::DaemonClient;
use crate::node_link::{NodeLink, NodeState};
pub use cross_check::{default_check_nodes, Confirmed};
use heat_notes::ensure_heat_is_payable;
pub(crate) use cross_check::STALE_NODE_SECS;
pub(crate) use unmined::unix_now;
use fuego_sdk::limit_order::{is_own_limit_order, OrderDeposit};

use fuego_sdk::*;
use fuego_sdk::notes::{exact_heat_notes, payable_payout, OutputRules, SendRules, SMALLEST_HEAT_NOTE, SMALLEST_XFG_NOTE};
use fuego_sdk::serialization::{add_treasury_fund_extra, DEPOSIT_TERM_LP, HEAT_TERM};
use fuego_sdk::transaction_builder::{
    build_commitment_spend_transaction, build_commitment_spend_xfg_fee_transaction,
    BuildCommitmentDestination, BuildDestination, CommitmentDeposit, DecoyEntry, MINIMUM_FEE,
};
use rand::seq::SliceRandom;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use zeroize::Zeroize;

/// Decoys per input. suite's MIN_TX_MIXIN_SIZE_V10: a mainnet mempool refuses
/// smaller rings.
const RING_MIXIN: usize = 8;
const IDLE_SYNC_INTERVAL: std::time::Duration = std::time::Duration::from_secs(30);
const FAILED_SYNC_PAUSE: std::time::Duration = std::time::Duration::from_secs(5);
/// Inputs per sweep transaction; keeps a sweep of many small outputs under the size limit.
const MAX_SWEEP_INPUTS: usize = 50;
/// CryptoNoteConfig.h SWAP_FEE_RATE_BPS / SWAP_FEE_RATE_DIVISOR (AFK taker fee).
const SWAP_FEE_RATE_BPS: u64 = 100;
const SWAP_FEE_RATE_DIVISOR: u64 = 10000;
/// Alias register, release and transfer are consensus-invalid before this block major version.
pub const ALIAS_MIN_BLOCK_MAJOR: u8 = 12;
/// Atomic units per coin (CryptoNoteConfig.h COIN).
const COIN: u64 = 10_000_000;
/// CryptoNoteConfig.h DEPOSIT_MIN_TERM / DEPOSIT_MAX_TERM (blocks).
const DEPOSIT_MIN_TERM: u32 = 5400;
const DEPOSIT_MAX_TERM: u32 = 64800;
/// CryptoNoteConfig.h HEAT_MINT_MIN_HEAT (0.1 HEAT).
const HEAT_MINT_MIN_HEAT: u64 = 1_000_000;
/// CryptoNoteConfig.h HEAT_MINT_PREMIUM_BPS (v11+).
const HEAT_MINT_PREMIUM_BPS: u64 = 100;
/// How far under the pool's current figure a swap or removal may declare its
/// payout. Consensus pays exactly what is declared and refuses more than the
/// pool gives, so declaring the full figure dies to any trade mined first.
const PAYOUT_HEADROOM_PERCENT: u128 = 1;

/// What to declare of a payout the pool prices at `current`: whole notes, `floor`
/// or more, and with headroom where that leaves room for it.
fn declared_payout(current: u64, floor: u64, smallest_note: u64) -> std::result::Result<u64, String> {
    let with_headroom = (current as u128 * (100 - PAYOUT_HEADROOM_PERCENT) / 100) as u64;
    payable_payout(floor.max(with_headroom), floor, current, smallest_note)
        .ok_or_else(|| format!("the pool pays {current}, which no whole notes match (smallest: {smallest_note})"))
}

/// Every amount passed over for want of decoys shows the node one more amount this
/// wallet holds, so a node that claims to have none learns this many at most.
const MAX_SCARCE_AMOUNTS: usize = 8;

#[derive(Default)]
struct HeatSelection {
    selected: Vec<fuego_sdk::scanner::CommitmentEntry>,
    decoys: Vec<Vec<(u32, [u8; 32])>>,
}

struct XfgSelection {
    selected: Vec<fuego_sdk::scanner::UtxoEntry>,
    decoys: Vec<Vec<DecoyEntry>>,
}

fn too_few_decoys(amounts: &std::collections::HashSet<u64>) -> String {
    let mut amounts: Vec<u64> = amounts.iter().copied().collect();
    amounts.sort_unstable();
    let amounts: Vec<String> =
        amounts.iter().map(|a| format!("{}.{:07}", a / COIN, a % COIN)).collect();
    format!(
        "fewer than {RING_MIXIN} other outputs share these amounts yet, so they cannot be sent: {}",
        amounts.join(", ")
    )
}

#[derive(Debug, PartialEq)]
pub struct HearthBalances {
    pub heat_unlocked: u64,
    /// HEAT in CDs, or in a transaction of ours that is not mined yet.
    pub heat_locked: u64,
    pub lp_shares: u64,
}

/// `amount` HEAT as notes owned by the (spend, view) keys.
fn heat_notes_for(
    amount: u64,
    largest: u64,
    (spend_pub, view_pub): ([u8; 32], [u8; 32]),
) -> std::result::Result<Vec<BuildCommitmentDestination>, String> {
    let notes = exact_heat_notes(amount, largest).map_err(|e| e.to_string())?;
    let note = |amount| BuildCommitmentDestination { amount, term: HEAT_TERM, spend_pub, view_pub };
    Ok(notes.into_iter().map(note).collect())
}

/// What an XFG selection has to cover besides the fee, and how the outputs that
/// are already known weigh on that fee.
struct XfgNeed {
    spent: u64,
    other_outputs: usize,
    requested_fee: u64,
}

impl XfgNeed {
    fn hearth(spent: u64, other_outputs: usize) -> Self {
        Self { spent, other_outputs, requested_fee: MINIMUM_FEE }
    }

    /// Totals to try in turn: with room for any change, then the bare minimum.
    fn totals(&self, rules: OutputRules) -> std::result::Result<[u64; 2], String> {
        let with_change = rules.fee_to_reserve(self.other_outputs, self.requested_fee);
        let without_change = rules.minimum_fee(self.other_outputs).max(self.requested_fee);
        let total = |fee| self.spent.checked_add(fee).ok_or("amount overflow");
        Ok([total(with_change)?, total(without_change)?])
    }
}

/// Integer square root (AmmPool.cpp isqrt128).
fn isqrt128(n: u128) -> u64 {
    if n <= 1 {
        return n as u64;
    }
    let mut x: u128 = n;
    let mut y: u128 = (x + 1) >> 1;
    while y < x {
        x = y;
        y = (x + n / x) >> 1;
    }
    x as u64
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct AfkLockSecret {
    secret: [u8; 32],
    pre_sig: Vec<u8>,
    amount: u64,
    timeout_hours: u32,
    pair: u8,
}

/// Counterparty HTLC hashlock = H(adaptor secret t), per chain family
/// (SwapHashLock.h): keccak256(t) for Solana/EVM, sha256(t) for UTXO pairs.
/// Never H(T) — the counterparty program verifies H(preimage) where the
/// preimage revealed by claim() is t, not the adaptor point T = t*G.
fn afk_hash_lock(pair: u8, secret: &[u8; 32]) -> String {
    match pair {
        // BCH=3, KMD=6, DCR=8, BTC=9, LTC=10 — sha256 like bchHashLockHex.
        3 | 6 | 8 | 9 | 10 => {
            use sha2::Digest;
            let h = sha2::Sha256::digest(secret);
            hex::encode(h)
        }
        // SOL=0, ETH=1, ARB=4, BASE=5, BNB=7, POLYGON=11, XMR=2 (fallback
        // digest; XMR uses a different path) — keccak256 like solHashLockHex.
        _ => hex::encode(fuego_crypto::cn_fast_hash(secret)),
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PendingTx {
    tx_hash: [u8; 32],
    key_images: Vec<[u8; 32]>,
    serialized_hex: String,
    created_height: u64,
}

#[derive(Clone)]
pub struct WalletService {
    pub wallet: Arc<Mutex<Wallet>>,
    pub daemon: DaemonClient,
    db: sled::Db,
    /// Hash of the last scanned block. Kept in memory with the height and written to
    /// disk only together with the scan state, so the two never disagree on disk.
    top: Arc<Mutex<Option<[u8; 32]>>>,
    testnet: bool,
    /// host:port of nodes asked to confirm Hearth figures of a remote node.
    check_nodes: Vec<String>,
    /// AFK adaptor secrets, keyed by lock id. In-memory only (like the C++
    /// WalletLegacy m_afkLockSecrets) — never persisted plaintext to sled.
    afk_secrets: Arc<Mutex<HashMap<String, AfkLockSecret>>>,
}

/// Background sync runner. Shares the wallet and daemon handles with the
/// service but never contends the server-facing mutex: the JSON-RPC handlers
/// stay responsive while sync batches are in flight.
#[derive(Clone)]
pub struct SyncEngine {
    pub wallet: Arc<Mutex<Wallet>>,
    pub daemon: DaemonClient,
    db: sled::Db,
    top: Arc<Mutex<Option<[u8; 32]>>>,
}

const KEY_HEIGHT: &[u8] = b"height";
const KEY_TOP_HASH: &[u8] = b"top_hash";
/// Which address received each owned output: Vec<([u8; 32], OutputOwner)>.
const KEY_OWNERS: &[u8] = b"owners";
/// Number of suite-scheme sub-addresses handed out (u32).
const KEY_SUBADDRESS_COUNT: &[u8] = b"subaddress_count";
/// Pre-suite-scheme sub-address indices to scan and sweep (Vec<u32>).
const KEY_LEGACY_SUBADDRESSES: &[u8] = b"legacy_subaddresses";
/// Set when the next sync must start over from genesis.
const KEY_RESCAN: &[u8] = b"rescan_requested";
/// Version of the scan rules the stored state was built with (u32).
const KEY_SCAN_VERSION: &[u8] = b"scan_version";
/// 2: vault secrets are reduced mod l (before, sc_check rejected most view keys,
/// so most wallets found no outputs) and sub-address outputs are detected.
/// 3: miner transactions are scanned and unlock times recorded.
/// State scanned under older rules is rebuilt once from genesis.
const SCAN_VERSION: u32 = 3;
/// Id of the wallet whose state this database holds (see `wallet_id`).
const KEY_WALLET_ID: &[u8] = b"wallet_id";
/// Deposits behind this wallet's limit orders, by order id. Kept across rescans.
const ORDER_DEPOSITS_TREE: &str = "order_deposits";

/// Stable, non-secret id for a wallet: the first 8 bytes of
/// Keccak("fuego-walletd-id" || spend_public || view_public), hex. Names its state directory.
pub fn wallet_id(keys: &fuego_sdk::scanner::WalletKeys) -> String {
    let mut data = b"fuego-walletd-id".to_vec();
    data.extend_from_slice(&keys.spend_public);
    data.extend_from_slice(&keys.view_public);
    hex::encode(&fuego_crypto::cn_fast_hash(&data)[..8])
}

fn require_alias_era(block_major_version: u8) -> std::result::Result<(), String> {
    if block_major_version < ALIAS_MIN_BLOCK_MAJOR {
        return Err(format!(
            "aliases need block major version {} (chain is at {})",
            ALIAS_MIN_BLOCK_MAJOR, block_major_version
        ));
    }
    Ok(())
}

fn db_get<T: serde::de::DeserializeOwned>(db: &sled::Db, key: &[u8]) -> Option<T> {
    db.get(key).ok().flatten().and_then(|b| bincode::deserialize::<T>(&b).ok())
}

fn db_put<T: serde::Serialize>(db: &sled::Db, key: &[u8], value: &T) {
    let _ = bincode::serialize(value).ok().and_then(|b| db.insert(key, b).ok());
}

/// Open (creating if needed) `<dir>/wallet_state.sled`, owner-only on Unix.
pub fn open_state_db(dir: &std::path::Path) -> Result<sled::Db> {
    std::fs::create_dir_all(dir).map_err(|e| SdkError::Storage(format!("create {dir:?}: {e}")))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    sled::open(dir.join("wallet_state.sled")).map_err(|e| SdkError::Storage(format!("sled open: {e}")))
}

fn meta_tree(db: &sled::Db) -> sled::Tree {
    db.open_tree("meta").expect("open meta tree")
}

impl WalletService {
    pub fn new(seed: [u8; 32], node: impl Into<NodeLink>, wallet_dir: PathBuf, testnet: bool) -> Result<Self> {
        Self::open(seed, node, open_state_db(&wallet_dir)?, testnet)
    }

    /// Open the wallet for `seed` on an already-open state database. Fails if the
    /// database holds another wallet's state.
    pub fn open(seed: [u8; 32], node: impl Into<NodeLink>, db: sled::Db, testnet: bool) -> Result<Self> {
        let wallet = Wallet::from_seed(seed)?;
        let id = wallet_id(&wallet.wallet_keys());
        match db_get::<String>(&db, KEY_WALLET_ID) {
            Some(stored) if stored != id => {
                return Err(SdkError::Storage(format!(
                    "state database belongs to wallet {stored}, not {id}"
                )));
            }
            Some(_) => {}
            None => {
                db_put(&db, KEY_WALLET_ID, &id);
                let _ = db.flush();
            }
        }

        let service = Self {
            wallet: Arc::new(Mutex::new(wallet)),
            daemon: DaemonClient::new(node),
            db,
            top: Arc::new(Mutex::new(None)),
            testnet,
            check_nodes: Vec::new(),
            afk_secrets: Arc::new(Mutex::new(HashMap::new())),
        };
        service.sync_engine().load_state();
        if db_get::<u32>(&service.db, KEY_SCAN_VERSION) != Some(SCAN_VERSION) {
            if service.wallet.lock().unwrap().height() > 0 {
                let _ = service.db.insert(KEY_RESCAN, &[1u8][..]);
            }
            db_put(&service.db, KEY_SCAN_VERSION, &SCAN_VERSION);
            let _ = service.db.flush();
        }
        Ok(service)
    }

    /// See `wallet_id`.
    pub fn id(&self) -> String {
        wallet_id(&self.wallet.lock().unwrap().wallet_keys())
    }

    /// True when (view_secret, spend_public) are this wallet's primary keys (hex).
    pub fn has_keys(&self, view_secret_hex: &str, spend_public_hex: &str) -> bool {
        let keys = self.wallet.lock().unwrap().wallet_keys();
        let eq = |hex_str: &str, key: &[u8; 32]| {
            let mut buf = [0u8; 32];
            let ok = hex::decode_to_slice(hex_str.trim(), &mut buf).is_ok()
                && buf.iter().zip(key).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0;
            buf.zeroize();
            ok
        };
        eq(view_secret_hex, &keys.view_secret) & eq(spend_public_hex, &keys.spend_public)
    }

    /// The wallet's primary address for the configured network.
    pub fn primary_address_string(&self) -> String {
        let keys = self.wallet.lock().unwrap().wallet_keys();
        let prefix = if self.testnet {
            fuego_crypto::TESTNET_ADDRESS_BASE58_PREFIX
        } else {
            fuego_crypto::ADDRESS_BASE58_PREFIX
        };
        fuego_crypto::make_address_with_prefix(&keys.spend_public, &keys.view_public, prefix).0
    }

    // ------------------------------------------------------------ state

    // ------------------------------------------------------------ sync

    /// One incremental sync round over /queryblockslite.bin. Returns the
    /// number of blocks scanned.
    pub async fn sync_once(&self) -> std::result::Result<u64, String> {
        self.sync_engine().sync_once().await
    }
}

impl SyncEngine {
    fn load_state(&self) {
        let db = &self.db;
        let wallet = self.wallet.lock().unwrap();

        if let Ok(Some(bytes)) = db.get(b"utxos") {
            if let Ok(utxos) = bincode::deserialize::<Vec<fuego_sdk::scanner::UtxoEntry>>(&bytes) {
                let snapshot = fuego_sdk::scanner::ScannerStateSnapshot {
                    height: db
                        .get(KEY_HEIGHT)
                        .ok()
                        .flatten()
                        .and_then(|b| bincode::deserialize::<u64>(&b).ok())
                        .unwrap_or(0),
                    utxos,
                    commitments: db
                        .get(b"commitments")
                        .ok()
                        .flatten()
                        .and_then(|b| bincode::deserialize::<Vec<fuego_sdk::scanner::CommitmentEntry>>(&b).ok())
                        .unwrap_or_default(),
                    spent_images: db
                        .get(b"spent")
                        .ok()
                        .flatten()
                        .and_then(|b| bincode::deserialize::<Vec<[u8; 32]>>(&b).ok())
                        .unwrap_or_default(),
                    history: db
                        .get(b"history")
                        .ok()
                        .flatten()
                        .and_then(|b| bincode::deserialize::<Vec<fuego_sdk::scanner::HistoryEntry>>(&b).ok())
                        .unwrap_or_default(),
                    owners: db_get(db, KEY_OWNERS).unwrap_or_default(),
                };
                wallet.restore_state(&snapshot);
            }
        }

        // Sub-addresses handed out so far, and legacy ones still to scan.
        let count: u32 = db_get(db, KEY_SUBADDRESS_COUNT).unwrap_or(0);
        if count > 0 {
            wallet.subaddress(count);
        }
        let legacy: Vec<u32> = db_get(db, KEY_LEGACY_SUBADDRESSES).unwrap_or_default();
        wallet.set_legacy_subaddresses(&legacy);

        // Re-reserve pending sends (persist-before-broadcast: never release
        // these automatically).
        if let Ok(Some(bytes)) = db.get(b"pending") {
            if let Ok(pending) = bincode::deserialize::<Vec<PendingTx>>(&bytes) {
                let images: Vec<[u8; 32]> = pending
                    .iter()
                    .flat_map(|p| p.key_images.clone())
                    .collect();
                wallet.reserve_pending(&images);
            }
        }
    }

    /// Write the scan state and the matching top-block hash in one atomic batch. The
    /// hash is read under the wallet lock, which the sync loop also holds while it
    /// advances both, so a crash or a cancelled sync never leaves the stored hash ahead
    /// of the stored height (that skipped the blocks in between on the next sync).
    fn persist_state(&self) {
        fn put<T: Serialize>(batch: &mut sled::Batch, key: &[u8], value: &T) {
            if let Ok(b) = bincode::serialize(value) {
                batch.insert(key, b);
            }
        }
        let mut batch = sled::Batch::default();
        {
            let wallet = self.wallet.lock().unwrap();
            let snapshot = wallet.snapshot_state();
            put(&mut batch, KEY_HEIGHT, &snapshot.height);
            put(&mut batch, b"utxos", &snapshot.utxos);
            put(&mut batch, b"commitments", &snapshot.commitments);
            put(&mut batch, b"spent", &snapshot.spent_images);
            put(&mut batch, b"history", &snapshot.history);
            put(&mut batch, KEY_OWNERS, &snapshot.owners);
            match self.top_hash() {
                Some(h) => put(&mut batch, KEY_TOP_HASH, &h),
                None => batch.remove(KEY_TOP_HASH),
            }
        }
        let _ = self.db.apply_batch(batch);
        let _ = self.db.flush();
    }

    fn top_hash(&self) -> Option<[u8; 32]> {
        if let Some(h) = *self.top.lock().unwrap() {
            return Some(h);
        }
        self.db
            .get(KEY_TOP_HASH)
            .ok()
            .flatten()
            .and_then(|b| bincode::deserialize::<[u8; 32]>(&b).ok())
    }

    fn remember_own_order_deposit(&self, extra: &[u8]) -> std::result::Result<(), String> {
        let Some(deposit) = OrderDeposit::from_extra(extra) else {
            return Ok(());
        };
        let spend_secret = self.wallet.lock().unwrap().wallet_keys().spend_secret;
        if is_own_limit_order(&spend_secret, &deposit.order_id, &deposit.address_hash) {
            self.record_order_deposit(&deposit)?;
        }
        Ok(())
    }

    /// The first record wins: what this wallet signed is never replaced by what
    /// a node serves later.
    fn record_order_deposit(&self, deposit: &OrderDeposit) -> std::result::Result<(), String> {
        let failed = |e: String| format!("cannot record the order deposit: {e}");
        let tree = self.db.open_tree(ORDER_DEPOSITS_TREE).map_err(|e| failed(e.to_string()))?;
        let bytes = bincode::serialize(deposit).map_err(|e| failed(e.to_string()))?;
        let _already_recorded = tree
            .compare_and_swap(deposit.order_id, None::<&[u8]>, Some(bytes))
            .map_err(|e| failed(e.to_string()))?;
        tree.flush().map_err(|e| failed(e.to_string()))?;
        Ok(())
    }

    fn order_deposit(&self, order_id: &[u8; 32]) -> Option<OrderDeposit> {
        let tree = self.db.open_tree(ORDER_DEPOSITS_TREE).ok()?;
        let bytes = tree.get(order_id).ok()??;
        bincode::deserialize(&bytes).ok()
    }

    fn pending(&self) -> Vec<PendingTx> {
        self.db
            .get(b"pending")
            .ok()
            .flatten()
            .and_then(|b| bincode::deserialize::<Vec<PendingTx>>(&b).ok())
            .unwrap_or_default()
    }

    fn store_pending(&self, list: &[PendingTx]) {
        let _ = bincode::serialize(list).ok().and_then(|b| self.db.insert(b"pending", b).ok());
        let _ = self.db.flush();
    }


    /// One incremental sync round over /queryblockslite.bin. Returns the
    /// number of blocks scanned.
    pub async fn sync_once(&self) -> std::result::Result<u64, String> {
        if matches!(self.db.get(KEY_RESCAN), Ok(Some(_))) {
            self.start_rescan();
        }
        let info = self.daemon.get_info().await?;
        let our_height = self.wallet.lock().unwrap().height();
        self.retry_missing_global_indices().await;

        if info.height <= our_height {
            return Ok(0);
        }

        // The daemon rejects locators whose LAST id is not the genesis hash
        // (Core.cpp findStartAndFullOffsets). Locator order is newest first,
        // genesis always last.
        let genesis_hex = self.daemon.get_block_hash(0).await?;
        let mut genesis = [0u8; 32];
        hex::decode_to_slice(genesis_hex.trim(), &mut genesis)
            .map_err(|e| format!("genesis hash: {e}"))?;

        let mut locator = self.known_blocks();
        locator.push(genesis);

        let resp = self.daemon.query_blocks_lite(&locator, 0).await?;
        let mut scanned = 0u64;
        // The answer starts at the first of these blocks that is on the chain.
        let shared = resp.items.first().map(|item| item.block_id);
        if let Some(shared) = shared.filter(|id| our_height > 0 && *id != locator[0]) {
            if !locator.contains(&shared) {
                return Err("the node answered from a block it was not asked about".into());
            }
            self.roll_back_to(&shared)?;
        }

        for (k, item) in resp.items.iter().enumerate() {
            let block_height = resp.start_height + k as u64;
            if locator.contains(&item.block_id) {
                continue;
            }

            if !item.block.is_empty() {
                match fuego_sdk::serialization::parse_block_coinbase(&item.block) {
                    Ok(coinbase) => {
                        self.scan_transaction(&coinbase.tx_hash, &coinbase.prefix, block_height)
                            .await?;
                    }
                    Err(e) => log::warn!("miner transaction of block {block_height} not scanned: {e}"),
                }
            }
            for txi in &item.tx_prefixes {
                self.remember_own_order_deposit(&txi.parsed.extra)?;
                self.scan_transaction(&txi.tx_hash, &txi.parsed, block_height).await?;
            }

            // Remove pending sends that confirmed in this block.
            self.confirm_pending(&item.tx_prefixes, block_height)?;

            let wallet = self.wallet.lock().unwrap();
            wallet.set_height(block_height);
            *self.top.lock().unwrap() = Some(item.block_id);
            drop(wallet);
            scanned += 1;
        }

        if scanned > 0 {
            // Reconcile deep-confirmed utxos against the daemon's key image
            // index (covers outputs spent before a seed restore).
            self.reconcile_spent(our_height).await;
            self.persist_state();
            self.save_checkpoint()?;
        }

        Ok(scanned)
    }

    async fn scan_transaction(
        &self,
        tx_hash: &[u8; 32],
        prefix: &fuego_sdk::serialization::TransactionPrefix,
        block_height: u64,
    ) -> std::result::Result<(), String> {
        let received = self
            .wallet
            .lock()
            .unwrap()
            .scan_tx_prefix(tx_hash, prefix, block_height)
            .map_err(|e| format!("scan: {e}"))?
            .0;
        if received == 0 {
            return Ok(());
        }
        match self.daemon.get_o_indexes(tx_hash).await {
            Ok(indices) => self.wallet.lock().unwrap().attach_global_indices(tx_hash, &indices),
            Err(e) => log::warn!("get_o_indexes failed for {}: {}", hex::encode(tx_hash), e),
        }
        Ok(())
    }

    /// Background sync loop; never returns.
    pub async fn sync_loop(&self) {
        loop {
            match self.sync_once().await {
                Ok(0) => self.daemon.node.wait_for_news(IDLE_SYNC_INTERVAL).await,
                Ok(n) => {
                    log::info!("Synced {} blocks", n);
                }
                Err(e) => {
                    let node = self.daemon.node.status();
                    if node.state == NodeState::Syncing {
                        log::info!("the node is at block {} of {}, waiting", node.height, node.target_height);
                    } else {
                        log::error!("Sync error: {}", e);
                    }
                    tokio::time::sleep(FAILED_SYNC_PAUSE).await;
                }
            }
        }
    }

    /// Drop scanned state so the next round starts from genesis (run only on the
    /// sync task, so no batch in flight re-advances the height afterwards).
    /// Pending sends stay reserved.
    fn start_rescan(&self) {
        {
            let wallet = self.wallet.lock().unwrap();
            wallet.reset_scan_state();
            let images: Vec<[u8; 32]> =
                self.pending().iter().flat_map(|p| p.key_images.clone()).collect();
            wallet.reserve_pending(&images);
            *self.top.lock().unwrap() = None;
            let _ = self.db.remove(KEY_TOP_HASH);
        }
        self.clear_checkpoints();
        self.persist_state();
        let _ = self.db.remove(KEY_RESCAN);
        let _ = self.db.flush();
        log::info!("rescanning from genesis");
    }

    /// Outputs whose `get_o_indexes` lookup failed during the scan have no global
    /// index yet, and coin selection skips them. Retry them each round.
    async fn retry_missing_global_indices(&self) {
        let missing: std::collections::BTreeSet<[u8; 32]> = {
            let wallet = self.wallet.lock().unwrap();
            wallet
                .utxos()
                .iter()
                .filter(|u| !u.has_global_index())
                .map(|u| u.tx_hash)
                .chain(
                    wallet
                        .snapshot_state()
                        .commitments
                        .iter()
                        .filter(|c| !c.has_global_index())
                        .map(|c| c.tx_hash),
                )
                .collect()
        };
        let mut attached = false;
        for tx_hash in missing {
            match self.daemon.get_o_indexes(&tx_hash).await {
                Ok(indices) => {
                    self.wallet.lock().unwrap().attach_global_indices(&tx_hash, &indices);
                    attached = true;
                }
                Err(e) => log::warn!("get_o_indexes retry failed for {}: {}", hex::encode(tx_hash), e),
            }
        }
        if attached {
            self.persist_state();
        }
    }

    /// Remove pending entries whose transaction is now in a scanned block.
    fn confirm_pending(
        &self,
        prefixes: &[fuego_sdk::serialization::TxPrefixInfo],
        block_height: u64,
    ) -> std::result::Result<(), String> {
        let (mined, pending): (Vec<_>, Vec<_>) = self
            .pending()
            .into_iter()
            .partition(|p| prefixes.iter().any(|prefix| prefix.tx_hash == p.tx_hash));
        if mined.is_empty() {
            return Ok(());
        }
        for sent in &mined {
            self.remember_mined_send(sent, block_height)?;
        }
        self.store_pending(&pending);
        Ok(())
    }

    /// Ask the daemon whether any of our unspent outputs' key images are
    /// spent. Best-effort: if the endpoint is unavailable, scan-based
    /// tracking remains in effect.
    async fn reconcile_spent(&self, _our_height: u64) {
        let utxos = self.wallet.lock().unwrap().utxos();
        for utxo in utxos {
            match self.daemon.is_key_image_spent(&utxo.key_image).await {
                Ok(true) => {
                    log::info!(
                        "key image {} marked spent by daemon (tx {})",
                        hex::encode(utxo.key_image),
                        hex::encode(utxo.tx_hash)
                    );
                    let wallet = self.wallet.lock().unwrap();
                    wallet.mark_spent(&[utxo.key_image]);
                }
                Ok(false) => {}
                Err(_) => return, // endpoint missing: stop, rely on scans
            }
        }
    }
}

impl WalletService {
    /// The background sync engine, detached from the service mutex.
    pub fn sync_engine(&self) -> SyncEngine {
        SyncEngine {
            wallet: self.wallet.clone(),
            daemon: self.daemon.clone(),
            db: self.db.clone(),
            top: self.top.clone(),
        }
    }

    // ------------------------------------------------------------ send

    /// Build, persist and broadcast a transaction. `anonymity` is the
    /// requested mixin (0: the default).
    pub async fn send_transaction(
        &self,
        destinations: &[(String, u64)],
        fee: u64,
        anonymity: u32,
    ) -> std::result::Result<String, String> {
        let mixin = self.send_mixin(anonymity);
        let rules = self.send_rules().await?;

        let mut need = XfgNeed { spent: 0, other_outputs: 0, requested_fee: fee.max(MINIMUM_FEE) };
        for (_, amount) in destinations {
            need.spent = need.spent.checked_add(*amount).ok_or("amount overflow")?;
            need.other_outputs += rules.outputs.payment(*amount).map_err(|e| e.to_string())?.len();
        }
        let XfgSelection { selected, decoys } = self.select_xfg(&need, mixin, rules.outputs).await?;

        let dests: Vec<(fuego_sdk::Address, u64)> = destinations
            .iter()
            .map(|(addr, amount)| (fuego_sdk::Address(addr.clone()), *amount))
            .collect();

        let built = {
            let wallet = self.wallet.lock().unwrap();
            wallet
                .build_with_selection(&selected, &dests, need.requested_fee, mixin, &decoys, rules, &mut rand::thread_rng())
                .map_err(|e| format!("build: {e}"))?
        };

        let key_images: Vec<[u8; 32]> = selected.iter().map(|u| u.key_image).collect();
        self.broadcast_built(built, key_images).await
    }

    async fn send_rules(&self) -> std::result::Result<SendRules, String> {
        Ok(SendRules::at(self.daemon.next_block_height().await?, self.testnet))
    }

    /// Mainnet rings never go below the default. A smaller request is honoured on
    /// testnet alone, where consensus still refuses it once an amount has eight outputs.
    fn send_mixin(&self, requested: u32) -> usize {
        let requested = (requested as usize).min(fuego_sdk::transaction_builder::MAX_MIXIN);
        match requested {
            0 => RING_MIXIN,
            _ if self.testnet => requested,
            _ => requested.max(RING_MIXIN),
        }
    }

    /// XFG outputs covering `need` and its fee, each with `mixin` decoys. Outputs whose
    /// amount too few others share are passed over.
    async fn select_xfg(
        &self,
        need: &XfgNeed,
        mixin: usize,
        rules: OutputRules,
    ) -> std::result::Result<XfgSelection, String> {
        let [mut needed, least] = need.totals(rules)?;
        let mut scarce = std::collections::HashSet::new();
        while scarce.len() < MAX_SCARCE_AMOUNTS {
            let selected = self
                .wallet
                .lock()
                .unwrap()
                .select_for_send(needed, &scarce, rules, &mut rand::thread_rng());
            let selected = match selected {
                Ok(selected) => selected,
                Err(_) if needed > least => {
                    needed = least;
                    continue;
                }
                Err(e) if scarce.is_empty() => return Err(format!("coin selection: {e}")),
                Err(e) => return Err(format!("coin selection: {e}. {}", too_few_decoys(&scarce))),
            };
            let found = self.fetch_decoys(&selected, mixin).await?;
            let short = selected.iter().zip(&found).filter(|(_, d)| d.is_none());
            let short: Vec<u64> = short.map(|(u, _)| u.amount).collect();
            if short.is_empty() {
                let decoys = found.into_iter().flatten().collect();
                return Ok(XfgSelection { selected, decoys });
            }
            scarce.extend(short);
        }
        Err(too_few_decoys(&scarce))
    }

    /// `mixin` decoys for each output, or None where the node has too few.
    async fn fetch_decoys(
        &self,
        selected: &[fuego_sdk::scanner::UtxoEntry],
        mixin: usize,
    ) -> std::result::Result<Vec<Option<Vec<DecoyEntry>>>, String> {
        let amounts: Vec<u64> = selected.iter().map(|u| u.amount).collect();
        let mut groups = self.daemon.get_random_outs(&amounts, (mixin + 1) as u64).await?;
        let mut decoys = Vec::with_capacity(selected.len());
        for utxo in selected {
            // Each group serves one input: two rings with the same decoys would
            // differ only in their real outputs.
            let Some(position) = groups.iter().position(|g| g.amount == utxo.amount) else {
                decoys.push(None);
                continue;
            };
            let mut entries: Vec<DecoyEntry> = groups
                .swap_remove(position)
                .outs
                .into_iter()
                .filter(|o| o.global_amount_index != utxo.global_index as u64)
                .map(|o| DecoyEntry {
                    global_index: o.global_amount_index as u32,
                    out_key: o.out_key,
                })
                .collect();
            entries.shuffle(&mut rand::thread_rng());
            entries.truncate(mixin);
            entries.sort_by_key(|e| e.global_index);
            decoys.push((entries.len() == mixin).then_some(entries));
        }
        Ok(decoys)
    }

    // ------------------------------------------------------------ sub-addresses

    fn address_prefix(&self) -> u64 {
        if self.testnet {
            fuego_crypto::TESTNET_ADDRESS_BASE58_PREFIX
        } else {
            fuego_crypto::ADDRESS_BASE58_PREFIX
        }
    }

    /// Suite-scheme sub-address `minor` (>= 1) as a string for this network.
    fn subaddress_string(&self, minor: u32) -> Option<String> {
        let (spend, view) = self.wallet.lock().unwrap().subaddress(minor)?;
        Some(fuego_crypto::make_address_with_prefix(&spend, &view, self.address_prefix()).0)
    }

    /// Hand out the next sub-address. Returns (index, address).
    pub fn create_subaddress(&self) -> std::result::Result<(u32, String), String> {
        let next = db_get::<u32>(&self.db, KEY_SUBADDRESS_COUNT).unwrap_or(0) + 1;
        let address = self.subaddress_string(next).ok_or("sub-address derivation failed")?;
        db_put(&self.db, KEY_SUBADDRESS_COUNT, &next);
        let _ = self.db.flush();
        Ok((next, address))
    }

    /// Every handed-out sub-address with its unspent balance, then legacy
    /// sub-addresses with the balance still waiting to be swept.
    pub fn list_subaddresses(&self) -> (Vec<(u32, String, u64)>, Vec<(u32, u64)>) {
        use fuego_sdk::scanner::OutputOwner;
        let count: u32 = db_get(&self.db, KEY_SUBADDRESS_COUNT).unwrap_or(0);
        let (balances, legacy) = {
            let wallet = self.wallet.lock().unwrap();
            (wallet.balance_by_owner(), wallet.legacy_subaddresses())
        };
        let subs = (1..=count)
            .filter_map(|n| {
                let addr = self.subaddress_string(n)?;
                Some((n, addr, *balances.get(&OutputOwner::Subaddress(n)).unwrap_or(&0)))
            })
            .collect();
        let legacy = legacy
            .into_iter()
            .map(|n| (n, *balances.get(&OutputOwner::LegacySubaddress(n)).unwrap_or(&0)))
            .collect();
        (subs, legacy)
    }

    /// Start scanning pre-suite-scheme sub-addresses (vault keys n, n + 1).
    /// New indices trigger one rescan from genesis, since their outputs may
    /// already be on chain. Returns true when a rescan was scheduled.
    pub fn register_legacy_subaddresses(&self, indices: &[u32]) -> bool {
        let grew = self.wallet.lock().unwrap().set_legacy_subaddresses(indices);
        if grew {
            let all = self.wallet.lock().unwrap().legacy_subaddresses();
            db_put(&self.db, KEY_LEGACY_SUBADDRESSES, &all);
            let _ = self.db.insert(KEY_RESCAN, &[1u8][..]);
            let _ = self.db.flush();
        }
        grew
    }

    /// Move every confirmed output on legacy sub-addresses to the primary
    /// address. Legacy sub-address 1's spend key equals the primary view key,
    /// so anything left there is spendable by whoever holds the view key.
    pub async fn sweep_legacy_subaddresses(&self) -> std::result::Result<Option<String>, String> {
        let selected: Vec<_> = self
            .wallet
            .lock()
            .unwrap()
            .legacy_utxos()
            .into_iter()
            .filter(|u| u.has_global_index())
            .collect();
        let own = self.primary_address_string();
        self.sweep_to(selected, &own).await.map(|(tx, _)| tx)
    }

    /// Send this wallet's confirmed outputs to `address`, at most `MAX_SWEEP_INPUTS`
    /// per transaction (largest first). Returns the tx hash, if one was sent, and how
    /// many outputs are left for the next call. Moves an older walletd wallet's funds
    /// into the vault wallet.
    pub async fn sweep_all_to(&self, address: &str) -> std::result::Result<(Option<String>, usize), String> {
        let selected: Vec<_> = self
            .wallet
            .lock()
            .unwrap()
            .spendable_utxos()
            .into_iter()
            .filter(|u| u.has_global_index())
            .collect();
        self.sweep_to(selected, address).await
    }

    async fn sweep_to(
        &self,
        mut selected: Vec<fuego_sdk::scanner::UtxoEntry>,
        address: &str,
    ) -> std::result::Result<(Option<String>, usize), String> {
        if selected.is_empty() {
            return Ok((None, 0));
        }
        selected.sort_by(|a, b| b.amount.cmp(&a.amount));
        let owned = selected.len();
        selected.truncate(MAX_SWEEP_INPUTS);
        let found = self.fetch_decoys(&selected, RING_MIXIN).await?;
        let amounts = selected.iter().map(|u| u.amount).collect();
        let (selected, decoys): (Vec<_>, Vec<_>) =
            selected.into_iter().zip(found).filter_map(|(u, d)| Some((u, d?))).unzip();
        if selected.is_empty() {
            return Err(too_few_decoys(&amounts));
        }
        let remaining = owned - selected.len();
        let total: u64 = selected.iter().map(|u| u.amount).sum();
        let rules = self.send_rules().await?;
        let swept = rules
            .outputs
            .settle_change(total, 0, MINIMUM_FEE)
            .map_err(|_| format!("balance {total} does not cover the fee"))?;
        let payment: u64 = swept.amounts.iter().sum();
        if payment == 0 {
            return Err(format!("balance {total} does not cover the fee"));
        }
        let to = fuego_sdk::Address(address.to_string());
        let built = {
            let wallet = self.wallet.lock().unwrap();
            wallet
                .build_with_selection(&selected, &[(to, payment)], swept.fee, RING_MIXIN, &decoys, rules, &mut rand::thread_rng())
                .map_err(|e| format!("build: {e}"))?
        };
        let key_images: Vec<[u8; 32]> = selected.iter().map(|u| u.key_image).collect();
        let tx = self.broadcast_built(built, key_images).await?;
        Ok((Some(tx), remaining))
    }

    /// Persist-before-broadcast + reserve + submit, shared by all send paths.
    /// The full serialized transaction is retained under `txs:<hash>` so
    /// payment proofs can be produced later.
    async fn broadcast_built(
        &self,
        built: fuego_sdk::transaction_builder::BuiltTransaction,
        key_images: Vec<[u8; 32]>,
    ) -> std::result::Result<String, String> {
        let tx_hash_hex = hex::encode(built.tx_hash);
        let serialized_hex = hex::encode(&built.serialized);
        {
            let key = format!("txs:{}", tx_hash_hex);
            let _ = self.db.insert(key.as_bytes(), serialized_hex.as_bytes());
        }

        let mut pending = self.sync_engine().pending();
        pending.push(PendingTx {
            tx_hash: built.tx_hash,
            key_images: key_images.clone(),
            serialized_hex: serialized_hex.clone(),
            created_height: self.wallet.lock().unwrap().height(),
        });
        self.sync_engine().store_pending(&pending);
        self.sync_engine().record_sent(&built.tx_hash, unix_now())?;
        {
            let wallet = self.wallet.lock().unwrap();
            wallet.reserve_pending(&key_images);
        }

        let status = self.daemon.send_raw_tx(&serialized_hex).await?;
        match status.as_str() {
            "OK" => {
                log::info!("Transaction {} submitted", tx_hash_hex);
            }
            "Failed" => {
                self.abandon_pending(built.tx_hash, &key_images);
                return Err(format!("daemon rejected transaction: {}", status));
            }
            other => {
                log::warn!(
                    "Transaction {} relay status: {} (inputs stay reserved)",
                    tx_hash_hex,
                    other
                );
            }
        }
        Ok(tx_hash_hex)
    }

    /// Drops a rejected transaction and frees the inputs no other pending
    /// transaction holds.
    fn abandon_pending(&self, tx_hash: [u8; 32], key_images: &[[u8; 32]]) {
        let mut pending = self.sync_engine().pending();
        pending.retain(|p| p.tx_hash != tx_hash);
        self.sync_engine().store_pending(&pending);
        let unheld: Vec<[u8; 32]> = key_images
            .iter()
            .filter(|image| !pending.iter().any(|p| p.key_images.contains(image)))
            .copied()
            .collect();
        self.wallet.lock().unwrap().release_pending(&unheld);
    }

    /// Fetch decoy commitment outputs for one deposit.
    async fn commitment_decoys(
        &self,
        deposit: &fuego_sdk::scanner::CommitmentEntry,
        mixin: usize,
    ) -> std::result::Result<Vec<(u32, [u8; 32])>, String> {
        let decoys = self.available_commitment_decoys(deposit, mixin).await?;
        if decoys.len() < mixin {
            return Err(format!(
                "MIXIN_COUNT_TOO_BIG: only {} commitment decoys available for amount {} (requested {})",
                decoys.len(),
                deposit.amount,
                mixin
            ));
        }
        Ok(decoys)
    }

    async fn available_commitment_decoys(
        &self,
        deposit: &fuego_sdk::scanner::CommitmentEntry,
        wanted: usize,
    ) -> std::result::Result<Vec<(u32, [u8; 32])>, String> {
        let entries = self
            .daemon
            .get_random_commitment_outs(deposit.amount, (wanted + 1) as u64, 0, deposit.term)
            .await?;
        let mut decoys: Vec<(u32, [u8; 32])> = entries
            .into_iter()
            .filter(|e| e.global_amount_index != deposit.global_index)
            .map(|e| (e.global_amount_index, e.commit_key))
            .collect();
        decoys.shuffle(&mut rand::thread_rng());
        decoys.truncate(wanted);
        decoys.sort_by_key(|(idx, _)| *idx);
        Ok(decoys)
    }

    /// create_afk_lock (WalletLegacy.cpp:2016): a self-transfer locked by
    /// unlock_time, with an Ed25519 adaptor pre-signature over the zero hash
    /// returned out-of-band for the swap counterparty.
    pub async fn create_afk_lock(
        &self,
        amount: u64,
        timeout_hours: u32,
        pair: u8,
    ) -> std::result::Result<(String, String, String, String), String> {
        if amount == 0 {
            return Err("amount must be > 0".into());
        }
        if timeout_hours == 0 || timeout_hours > 200 {
            return Err("timeout_hours must be in 1..=200".into());
        }

        // 1% taker fee folded into the locked amount.
        let fee_bob = amount * SWAP_FEE_RATE_BPS / SWAP_FEE_RATE_DIVISOR;
        let owed = amount.checked_add(fee_bob).ok_or("amount overflow")?;
        let rules = self.send_rules().await?;
        let total = match rules.outputs {
            OutputRules::Digits => owed,
            OutputRules::Notes => owed.checked_next_multiple_of(SMALLEST_XFG_NOTE).ok_or("amount overflow")?,
        };
        let unlock_time = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(|e| e.to_string())?
            .as_secs()
            + (timeout_hours as u64) * 3600;

        let own_address = self.primary_address_string();
        let payment = rules.outputs.payment(total).map_err(|e| e.to_string())?;
        let need = XfgNeed { spent: total, other_outputs: payment.len(), requested_fee: MINIMUM_FEE };
        let XfgSelection { selected, decoys } = self.select_xfg(&need, RING_MIXIN, rules.outputs).await?;
        let built = {
            let wallet = self.wallet.lock().unwrap();
            wallet
                .build_with_selection_ext(
                    &selected,
                    &[(fuego_sdk::Address(own_address.clone()), total)],
                    need.requested_fee,
                    RING_MIXIN,
                    &decoys,
                    unlock_time,
                    rules,
                    &mut rand::thread_rng(),
                )
                .map_err(|e| format!("build: {e}"))?
        };

        // Adaptor pre-signature material.
        let keys = self.wallet.lock().unwrap().wallet_keys();
        let zero_hash = [0u8; 32];
        let (secret, adaptor_point, pre_sig) = fuego_crypto::ring::generate_afk_lock_data(
            &zero_hash,
            &keys.spend_public,
            &keys.spend_secret,
            &mut rand::thread_rng(),
        )
        .ok_or("adaptor pre-signature generation failed")?;

        // hashLock = H(t): claim() reveals the adaptor secret t as the HTLC
        // preimage, so the hashlock committed here MUST be H(t) — never the
        // adaptor point T = t*G (SwapHashLock.h). SHA-256 for UTXO pairs,
        // keccak256 for Solana/EVM, matching the counterparty programs.
        let hash_lock = afk_hash_lock(pair, &secret);

        let key_images: Vec<[u8; 32]> = selected.iter().map(|u| u.key_image).collect();
        let lock_id = hex::encode(built.tx_hash);
        self.broadcast_built(built, key_images).await?;

        // Keep the AFK secret in memory only (like WalletLegacy
        // m_afkLockSecrets). Persisting t plaintext would let any local
        // reader of wallet_state.sled complete the adaptor signature.
        let afk = AfkLockSecret {
            secret,
            pre_sig: pre_sig.to_vec(),
            amount,
            timeout_hours,
            pair,
        };
        self.afk_secrets
            .lock()
            .unwrap()
            .insert(lock_id.clone(), afk);

        Ok((
            lock_id,
            hex::encode(adaptor_point),
            hex::encode(pre_sig),
            hash_lock,
        ))
    }

    /// mint_heat: burn XFG, mint HEAT at the Hearth oracle price.
    pub async fn mint_heat(
        &self,
        xfg_burned: u64,
        confirmed: Confirmed,
    ) -> std::result::Result<String, String> {
        let heat_minted = self.estimate_minted_heat(xfg_burned).await?.accepted(confirmed)?;
        if heat_minted < HEAT_MINT_MIN_HEAT {
            return Err(format!(
                "minted HEAT {} below minimum {}",
                heat_minted, HEAT_MINT_MIN_HEAT
            ));
        }

        let heat_notes = self.mint_notes(heat_minted).await?;
        let keys = self.wallet.lock().unwrap().wallet_keys();
        let need = XfgNeed::hearth(xfg_burned, heat_notes.len());
        let XfgSelection { selected, decoys } = self.select_xfg(&need, RING_MIXIN, OutputRules::Notes).await?;

        let mixin = RING_MIXIN;
        let inputs: Vec<fuego_sdk::transaction_builder::SpendableOutput> =
            selected.iter().map(|u| u.into()).collect();
        let built = fuego_sdk::transaction_builder::build_mint_transaction(
            &inputs,
            &decoys,
            mixin,
            xfg_burned,
            &heat_notes,
            &keys.view_secret,
            (&keys.spend_public, &keys.view_public),
            need.requested_fee,
            &mut rand::thread_rng(),
        )
        .map_err(|e| format!("build: {e}"))?;

        let key_images = selected.iter().map(|u| u.key_image).collect();
        self.broadcast_built(built, key_images).await
    }

    /// The output a swap would declare now, or why consensus or the caller's
    /// minimum refuses it. direction: 0 = XFG→HEAT, 1 = HEAT→XFG.
    async fn priced_swap(
        &self,
        direction: u8,
        input_amount: u64,
        min_output: u64,
        accept_single_node: bool,
    ) -> std::result::Result<u64, String> {
        if input_amount == 0 {
            return Err("input_amount must be > 0".into());
        }
        if direction > 1 {
            return Err("direction must be 0 (XFG->HEAT) or 1 (HEAT->XFG)".into());
        }
        if min_output == 0 {
            return Err("min_output must be > 0".into());
        }
        let sells_xfg = direction == 0;
        if !sells_xfg {
            ensure_heat_is_payable(input_amount)?;
        }
        let (curve_output, reserve_xfg, reserve_heat) =
            self.best_swap(sells_xfg, input_amount, accept_single_node).await?;
        if curve_output == 0 {
            return Err("the pool cannot price this swap".into());
        }
        if curve_output < min_output {
            return Err(format!("output {} is below min_output {}", curve_output, min_output));
        }
        let smallest_note = if sells_xfg { SMALLEST_HEAT_NOTE } else { SMALLEST_XFG_NOTE };
        let output = declared_payout(curve_output, min_output, smallest_note)?;
        if swap_exceeds_price_band(sells_xfg, input_amount, output, reserve_xfg, reserve_heat) {
            return Err("swap would move the pool price past the per-block limit".into());
        }
        Ok(output)
    }

    /// Hearth AMM swap (XFG↔HEAT) on the constant-product curve, 1% fee.
    /// Validation/settlement follow the v11 delta model (Blockchain.cpp
    /// TX_EXTRA_AMM_SWAP_AUTH).
    pub async fn amm_swap(
        &self,
        direction: u8,
        input_amount: u64,
        min_output: u64,
        accept_single_node: bool,
    ) -> std::result::Result<String, String> {
        let output = self.priced_swap(direction, input_amount, min_output, accept_single_node).await?;
        let largest_heat_note = self.largest_open_heat_note().await?;
        let mixin = RING_MIXIN;

        if direction == 0 {
            let keys = self.wallet.lock().unwrap().wallet_keys();
            let heat_notes = exact_heat_notes(output, largest_heat_note).map_err(|e| e.to_string())?;
            let need = XfgNeed::hearth(input_amount, heat_notes.len());
            let XfgSelection { selected, decoys } = self.select_xfg(&need, mixin, OutputRules::Notes).await?;
            let inputs: Vec<fuego_sdk::transaction_builder::SpendableOutput> =
                selected.iter().map(|u| u.into()).collect();
            let built = fuego_sdk::transaction_builder::build_swap_xfg_to_heat_transaction(
                &inputs,
                &decoys,
                mixin,
                input_amount,
                &heat_notes,
                min_output,
                (&keys.spend_public, &keys.view_public),
                &keys.view_secret,
                need.requested_fee,
                &mut rand::thread_rng(),
            )
            .map_err(|e| format!("build: {e}"))?;

            let key_images = selected.iter().map(|u| u.key_image).collect();
            return self.broadcast_built(built, key_images).await;
        }

        if output <= MINIMUM_FEE {
            return Err("swap output does not cover the XFG fee".into());
        }

        let keys = self.wallet.lock().unwrap().wallet_keys();
        let HeatSelection { selected, decoys } = self.select_heat(input_amount).await?;
        let spends: Vec<CommitmentDeposit> = selected
            .iter()
            .map(|d| CommitmentDeposit {
                amount: d.amount,
                commit_key: d.commit_key,
                key_scalar: d.key_scalar,
                key_image: d.key_image,
                global_index: d.global_index,
                claimed_interest: 0,
            })
            .collect();

        let built = fuego_sdk::transaction_builder::build_swap_heat_to_xfg_transaction(
            &spends,
            &decoys,
            mixin,
            input_amount,
            output,
            min_output,
            (&keys.spend_public, &keys.view_public),
            largest_heat_note,
            &keys.view_secret,
            MINIMUM_FEE,
            &mut rand::thread_rng(),
        )
        .map_err(|e| format!("build: {e}"))?;

        let key_images: Vec<[u8; 32]> = selected.iter().map(|d| d.key_image).collect();
        self.broadcast_built(built, key_images).await
    }

    /// Hearth LP add: deposit XFG + HEAT at the pool ratio, mint LP shares
    /// (ammMintLpShares, AmmPool.cpp). Requires BOTH assets (no single-sided
    /// mints).
    pub async fn lp_add(
        &self,
        amount_xfg: u64,
        amount_heat: u64,
        confirmed: Confirmed,
    ) -> std::result::Result<String, String> {
        ensure_heat_is_payable(amount_heat)?;
        let shares = self.estimate_lp_shares(amount_xfg, amount_heat).await?.accepted(confirmed)?;
        let largest_heat_note = self.largest_open_heat_note().await?;
        let keys = self.wallet.lock().unwrap().wallet_keys();

        let HeatSelection { selected: selected_heat, decoys: heat_decoys } =
            self.select_heat(amount_heat).await?;
        let found_heat: u64 = selected_heat.iter().map(|d| d.amount).sum();
        let heat_change = exact_heat_notes(found_heat - amount_heat, largest_heat_note).map_err(|e| e.to_string())?;

        let lp_output = 1;
        let need = XfgNeed::hearth(amount_xfg, lp_output + heat_change.len());
        let XfgSelection { selected: selected_xfg, decoys: xfg_decoys } =
            self.select_xfg(&need, RING_MIXIN, OutputRules::Notes).await?;

        let xfg_inputs: Vec<fuego_sdk::transaction_builder::SpendableOutput> =
            selected_xfg.iter().map(|u| u.into()).collect();
        let heat_deposits: Vec<CommitmentDeposit> = selected_heat
            .iter()
            .map(|d| CommitmentDeposit {
                amount: d.amount,
                commit_key: d.commit_key,
                key_scalar: d.key_scalar,
                key_image: d.key_image,
                global_index: d.global_index,
                claimed_interest: 0,
            })
            .collect();

        let built = fuego_sdk::transaction_builder::build_lp_add_transaction(
            &xfg_inputs,
            &xfg_decoys,
            &heat_deposits,
            &heat_decoys,
            amount_xfg,
            amount_heat,
            shares,
            largest_heat_note,
            &keys.view_secret,
            (&keys.spend_public, &keys.view_public),
            need.requested_fee,
            &mut rand::thread_rng(),
        )
        .map_err(|e| format!("build: {e}"))?;

        let mut key_images: Vec<[u8; 32]> = selected_xfg.iter().map(|u| u.key_image).collect();
        key_images.extend(selected_heat.iter().map(|d| d.key_image));
        self.broadcast_built(built, key_images).await
    }

    /// What the pool pays for `lp_shares` now (ammGetWithdrawalAmounts). The
    /// transaction declares these amounts, so consensus pays exactly them.
    async fn lp_remove_payout(
        &self,
        lp_shares: u64,
        min_xfg: u64,
        min_heat: u64,
        accept_single_node: bool,
    ) -> std::result::Result<(u64, u64), String> {
        if lp_shares == 0 {
            return Err("shares must be > 0".into());
        }
        let (pool_xfg, pool_heat) = self.best_withdrawal(lp_shares, accept_single_node).await?;
        if pool_xfg < min_xfg || pool_heat < min_heat {
            return Err(format!("withdrawal below minimum: {pool_xfg} XFG / {pool_heat} HEAT"));
        }
        let xfg = declared_payout(pool_xfg, min_xfg, SMALLEST_XFG_NOTE)?;
        let heat = declared_payout(pool_heat, min_heat, SMALLEST_HEAT_NOTE)?;
        if xfg <= MINIMUM_FEE {
            return Err("withdrawal does not cover the XFG fee".into());
        }
        Ok((xfg, heat))
    }

    /// Hearth LP remove: burn LP shares, withdraw proportional reserves
    /// (ammGetWithdrawalAmounts, AmmPool.cpp).
    pub async fn lp_remove(
        &self,
        lp_shares: u64,
        min_xfg: u64,
        min_heat: u64,
        accept_single_node: bool,
    ) -> std::result::Result<String, String> {
        let (payout_xfg, payout_heat) =
            self.lp_remove_payout(lp_shares, min_xfg, min_heat, accept_single_node).await?;

        let largest_heat_note = self.largest_open_heat_note().await?;
        let keys = self.wallet.lock().unwrap().wallet_keys();

        let lp: Vec<fuego_sdk::scanner::CommitmentEntry> = self
            .wallet
            .lock()
            .unwrap()
            .lp_outputs()
            .into_iter()
            .filter(|d| d.has_global_index())
            .collect();
        let mut selected = Vec::new();
        let mut found = 0u64;
        for entry in lp {
            found += entry.amount;
            selected.push(entry);
            if found >= lp_shares {
                break;
            }
        }
        if found < lp_shares {
            return Err(format!("insufficient LP shares: need {}, have {}", lp_shares, found));
        }
        // Burn the exact share count: withdraw (lp_shares) of the selected
        // deposits; the remainder of the last deposit is returned as change
        // below via heat/xfg outputs only when it is a whole commitment —
        // LP change is not representable, so require exact coverage.
        let selected_total: u64 = selected.iter().map(|d| d.amount).sum();
        if selected_total != lp_shares {
            return Err(format!(
                "LP deposit selection {} does not exactly match shares {} (LP change unsupported)",
                selected_total, lp_shares
            ));
        }

        let mut decoys = Vec::with_capacity(selected.len());
        for deposit in &selected {
            // Consensus asks for no more ring members than the exact share count has
            // outputs, so a lone position can still be withdrawn.
            decoys.push(self.available_commitment_decoys(deposit, RING_MIXIN).await?);
        }
        let spends: Vec<CommitmentDeposit> = selected
            .iter()
            .map(|d| CommitmentDeposit {
                amount: d.amount,
                commit_key: d.commit_key,
                key_scalar: d.key_scalar,
                key_image: d.key_image,
                global_index: d.global_index,
                claimed_interest: 0,
            })
            .collect();

        let built = fuego_sdk::transaction_builder::build_lp_remove_transaction(
            &spends,
            &decoys,
            RING_MIXIN,
            payout_xfg,
            payout_heat,
            largest_heat_note,
            &keys.view_secret,
            (&keys.spend_public, &keys.view_public),
            MINIMUM_FEE,
            &mut rand::thread_rng(),
        )
        .map_err(|e| format!("build: {e}"))?;

        let key_images: Vec<[u8; 32]> = selected.iter().map(|d| d.key_image).collect();
        self.broadcast_built(built, key_images).await
    }

    /// create_cd / heat_cd: lock HEAT into a finite-term CD. The only CD
    /// type on the chain is HEAT-denominated (DEPOSIT_ARCHITECTURE.md: the
    /// legacy COLD/XFG system was removed); spending HEAT deposits builds a
    /// CD commitment output with a finite block term plus a banking fee
    /// burned to the treasury via the 0xFF extra.
    async fn heat_cd_core(
        &self,
        amount: u64,
        term_blocks: u32,
        banking_fee: u64,
    ) -> std::result::Result<String, String> {
        if amount == 0 {
            return Err("amount must be > 0".into());
        }
        if term_blocks == 0 {
            return Err("term must be > 0 blocks".into());
        }
        let banking_fee = if banking_fee == 0 {
            (amount / 1000).max(1)
        } else {
            banking_fee
        };

        // The fee is the difference between inputs and outputs, so the
        // selection must cover amount + banking_fee + fee.
        let needed = amount.checked_add(banking_fee).and_then(|v| v.checked_add(MINIMUM_FEE)).ok_or("amount overflow")?;
        let HeatSelection { selected, decoys } = self.select_heat(needed).await?;
        let found: u64 = selected.iter().map(|d| d.amount).sum();

        let fee = MINIMUM_FEE;
        let mixin = RING_MIXIN;

        let keys = self.wallet.lock().unwrap().wallet_keys();
        let heat_change = found.checked_sub(amount).and_then(|v| v.checked_sub(banking_fee)).and_then(|v| v.checked_sub(fee)).ok_or("amount underflow")?;

        let mut commitment_dests = vec![BuildCommitmentDestination {
            amount,
            term: term_blocks,
            view_pub: keys.view_public,
            spend_pub: keys.spend_public,
        }];
        if heat_change > 0 {
            commitment_dests.push(BuildCommitmentDestination {
                amount: heat_change,
                term: HEAT_TERM,
                view_pub: keys.view_public,
                spend_pub: keys.spend_public,
            });
        }

        let mut extra_extra = Vec::new();
        add_treasury_fund_extra(&mut extra_extra, 1 /* HEAT */, banking_fee);

        let spends: Vec<CommitmentDeposit> = selected
            .iter()
            .map(|d| CommitmentDeposit {
                amount: d.amount,
                commit_key: d.commit_key,
                key_scalar: d.key_scalar,
                key_image: d.key_image,
                global_index: d.global_index,
                claimed_interest: 0,
            })
            .collect();
        let built = build_commitment_spend_transaction(
            &spends,
            &decoys,
            mixin,
            &[],
            &commitment_dests,
            &keys.view_secret,
            fee,
            &extra_extra,
            &mut rand::thread_rng(),
        )
        .map_err(|e| format!("build: {e}"))?;

        let key_images: Vec<[u8; 32]> = selected.iter().map(|d| d.key_image).collect();
        self.broadcast_built(built, key_images).await
    }

    /// create_cd: HEAT CD with an explicit block term (the GUI passes
    /// duration_blocks directly). The 8 HEAT tier (80,000,000 atomic) is
    /// epoch-to-epoch only: a single 1-epoch (EPOCH_DURATION_BLOCKS) term
    /// that auto-rolls at each epoch boundary until the user withdraws.
    pub async fn create_cd(
        &self,
        amount: u64,
        term_blocks: u32,
    ) -> std::result::Result<String, String> {
        let epoch_blocks: u64 = if self.testnet { 10 } else { 900 };
        // 8 HEAT tier: epoch-to-epoch auto-rollover CD (1 epoch term).
        if amount == 8 * COIN {
            if term_blocks != epoch_blocks as u32 {
                return Err(format!(
                    "8 HEAT CDs are epoch-to-epoch only (term must be {} blocks)",
                    epoch_blocks
                ));
            }
        } else if term_blocks < DEPOSIT_MIN_TERM || term_blocks > DEPOSIT_MAX_TERM {
            return Err(format!(
                "term must be in {}..={} blocks",
                DEPOSIT_MIN_TERM, DEPOSIT_MAX_TERM
            ));
        }
        self.heat_cd_core(amount, term_blocks, 0).await
    }

    /// heat_cd: HEAT CD with the term expressed in epochs (CLI-style).
    pub async fn heat_cd(
        &self,
        amount: u64,
        epochs: u32,
        banking_fee: u64,
    ) -> std::result::Result<String, String> {
        if epochs == 0 {
            return Err("epochs must be > 0".into());
        }
        let epoch_blocks: u64 = if self.testnet { 10 } else { 900 };
        let term_blocks = (epochs as u64 * epoch_blocks) as u32;
        if term_blocks < DEPOSIT_MIN_TERM || term_blocks > DEPOSIT_MAX_TERM {
            return Err(format!(
                "term must be in {}..={} blocks",
                DEPOSIT_MIN_TERM, DEPOSIT_MAX_TERM
            ));
        }
        self.heat_cd_core(amount, term_blocks, banking_fee).await
    }

    /// claim_cd: spend all mature finite-term deposits back to ourselves.
    pub async fn claim_cd(&self) -> std::result::Result<String, String> {
        let height = self.wallet.lock().unwrap().height();
        let deposits: Vec<fuego_sdk::scanner::CommitmentEntry> = self
            .wallet
            .lock()
            .unwrap()
            .deposits()
            .into_iter()
            .filter(|d| d.block_height + d.term as u64 <= height && d.has_global_index())
            .collect();
        if deposits.is_empty() {
            return Err("no mature deposits to claim".into());
        }

        let fee = MINIMUM_FEE;

        let mut interests = Vec::with_capacity(deposits.len());
        for deposit in &deposits {
            let cd_yield = self
                .daemon
                .estimate_cd_yield(deposit.amount, deposit.block_height as u32, deposit.term)
                .await?;
            interests.push(cd_yield.claimable_interest);
        }

        let mut total: u64 = 0;
        for (d, i) in deposits.iter().zip(interests.iter()) {
            total = total.checked_add(d.amount.checked_add(*i).ok_or("amount overflow")?).ok_or("amount overflow")?;
        }
        if total <= fee {
            return Err("deposit total below fee".into());
        }

        let mixin = RING_MIXIN;
        let mut decoys = Vec::with_capacity(deposits.len());
        for deposit in &deposits {
            decoys.push(self.commitment_decoys(deposit, mixin).await?);
        }

        let keys = self.wallet.lock().unwrap().wallet_keys();
        let payout = OutputRules::Notes.settle_change(total, 0, fee).map_err(|e| e.to_string())?;
        let key_dests: Vec<BuildDestination> = payout
            .amounts
            .iter()
            .map(|amount| BuildDestination {
                amount: *amount,
                spend_pub: keys.spend_public,
                view_pub: keys.view_public,
            })
            .collect();

        let spends: Vec<CommitmentDeposit> = deposits
            .iter()
            .zip(interests.iter())
            .map(|(d, interest)| CommitmentDeposit {
                amount: d.amount,
                commit_key: d.commit_key,
                key_scalar: d.key_scalar,
                key_image: d.key_image,
                global_index: d.global_index,
                claimed_interest: *interest,
            })
            .collect();
        let built = build_commitment_spend_transaction(
            &spends,
            &decoys,
            mixin,
            &key_dests,
            &[],
            &keys.view_secret,
            fee,
            &[],
            &mut rand::thread_rng(),
        )
        .map_err(|e| format!("build: {e}"))?;

        let key_images: Vec<[u8; 32]> = deposits.iter().map(|d| d.key_image).collect();
        self.broadcast_built(built, key_images).await
    }

    /// rollover_cd: reinvest a single matured CD (principal + accrued
    /// interest) into a new finite-term commitment. `new_term` is in blocks;
    /// when 0 the original term is kept. For the 8 HEAT tier the term is
    /// always one epoch (epoch-to-epoch auto-rollover).
    pub async fn rollover_cd(
        &self,
        cd_id: &str,
        new_term: u32,
    ) -> std::result::Result<String, String> {
        let id_bytes = hex::decode(cd_id).map_err(|_| "invalid cd_id".to_string())?;
        if id_bytes.len() != 32 {
            return Err("invalid cd_id length".into());
        }
        let mut want = [0u8; 32];
        want.copy_from_slice(&id_bytes);

        let height = self.wallet.lock().unwrap().height();
        let deposits: Vec<fuego_sdk::scanner::CommitmentEntry> = self
            .wallet
            .lock()
            .unwrap()
            .deposits()
            .into_iter()
            .filter(|d| d.tx_hash == want && d.has_global_index())
            .collect();
        let deposit = deposits
            .first()
            .ok_or("deposit not found or already spent")?;
        if deposit.block_height + deposit.term as u64 > height {
            return Err("deposit is not yet mature".into());
        }

        let interest = self
            .daemon
            .estimate_cd_yield(deposit.amount, deposit.block_height as u32, deposit.term)
            .await?
            .claimable_interest;
        let rolled_amount = deposit.amount.saturating_add(interest);

        let epoch_blocks: u64 = if self.testnet { 10 } else { 900 };
        // 8 HEAT tier is epoch-to-epoch only; keep one epoch on rollover.
        let term_blocks: u32 = if deposit.amount == 8 * COIN {
            epoch_blocks as u32
        } else if new_term == 0 {
            deposit.term
        } else {
            new_term
        };
        if deposit.amount != 8 * COIN
            && (term_blocks < DEPOSIT_MIN_TERM || term_blocks > DEPOSIT_MAX_TERM)
        {
            return Err(format!(
                "new term must be in {}..={} blocks",
                DEPOSIT_MIN_TERM, DEPOSIT_MAX_TERM
            ));
        }

        let fee = MINIMUM_FEE;
        let mixin = RING_MIXIN;
        let decoys = self.commitment_decoys(deposit, mixin).await?;
        let keys = self.wallet.lock().unwrap().wallet_keys();

        let commitment_dests = vec![BuildCommitmentDestination {
            amount: rolled_amount,
            term: term_blocks,
            view_pub: keys.view_public,
            spend_pub: keys.spend_public,
        }];

        let spends = vec![CommitmentDeposit {
            amount: deposit.amount,
            commit_key: deposit.commit_key,
            key_scalar: deposit.key_scalar,
            key_image: deposit.key_image,
            global_index: deposit.global_index,
            claimed_interest: interest,
        }];
        let built = build_commitment_spend_transaction(
            &spends,
            std::slice::from_ref(&decoys),
            mixin,
            &[],
            &commitment_dests,
            &keys.view_secret,
            fee,
            &[],
            &mut rand::thread_rng(),
        )
        .map_err(|e| format!("build: {e}"))?;

        let key_images: Vec<[u8; 32]> = vec![deposit.key_image];
        self.broadcast_built(built, key_images).await
    }

    /// send_heat: transfer HEAT to another address, in bills, so that both the
    /// payment and the change have decoys to be spent among. HEAT in equals
    /// HEAT out, as settlement requires; the network fee is XFG.
    pub async fn send_heat(
        &self,
        address: &str,
        amount: u64,
    ) -> std::result::Result<String, String> {
        if amount == 0 {
            return Err("amount must be > 0".into());
        }
        ensure_heat_is_payable(amount)?;
        let recipient = fuego_crypto::parse_address(address)
            .ok_or_else(|| format!("invalid destination address: {}", address))?;

        let HeatSelection { selected, decoys } = self.select_heat(amount).await?;
        let found: u64 = selected.iter().map(|d| d.amount).sum();
        let largest_heat_note = self.largest_open_heat_note().await?;
        let keys = self.wallet.lock().unwrap().wallet_keys();
        let own = (keys.spend_public, keys.view_public);
        let mut commitment_dests = heat_notes_for(amount, largest_heat_note, recipient)?;
        commitment_dests.extend(heat_notes_for(found - amount, largest_heat_note, own)?);
        let fee_inputs = self
            .xfg_inputs(&XfgNeed::hearth(0, commitment_dests.len()))
            .await
            .map_err(|e| format!("the network fee is paid in XFG: {e}"))?;

        let mut extra = Vec::new();
        fuego_sdk::serialization::add_heat_send_auth_extra(&mut extra, amount);

        let spends: Vec<CommitmentDeposit> = selected
            .iter()
            .map(|d| CommitmentDeposit {
                amount: d.amount,
                commit_key: d.commit_key,
                key_scalar: d.key_scalar,
                key_image: d.key_image,
                global_index: d.global_index,
                claimed_interest: 0,
            })
            .collect();
        let built = build_commitment_spend_xfg_fee_transaction(
            &spends,
            &decoys,
            &fee_inputs.inputs,
            &fee_inputs.decoys,
            &commitment_dests,
            (&keys.spend_public, &keys.view_public),
            &keys.view_secret,
            MINIMUM_FEE,
            &extra,
            &mut rand::thread_rng(),
        )
        .map_err(|e| format!("build: {e}"))?;

        let mut key_images: Vec<[u8; 32]> = selected.iter().map(|d| d.key_image).collect();
        key_images.extend(fee_inputs.key_images);
        self.broadcast_built(built, key_images).await
    }

    /// HEAT outputs covering `needed`, each with decoys. Bills come before odd
    /// amounts, and outputs whose amount too few others share are passed over.
    async fn select_heat(
        &self,
        needed: u64,
    ) -> std::result::Result<HeatSelection, String> {
        let mut spendable = self.wallet.lock().unwrap().heat_outputs();
        spendable.retain(|entry| entry.has_global_index());
        spendable.sort_by_key(|entry| std::cmp::Reverse(entry.amount));

        let mut scarce = std::collections::HashSet::new();
        let mut selection = HeatSelection::default();
        let mut found = 0u64;
        for entry in spendable {
            if found >= needed || scarce.len() == MAX_SCARCE_AMOUNTS {
                break;
            }
            if scarce.contains(&entry.amount) {
                continue;
            }
            let decoys = self.available_commitment_decoys(&entry, RING_MIXIN).await?;
            if decoys.len() < RING_MIXIN {
                scarce.insert(entry.amount);
                continue;
            }
            found = found.checked_add(entry.amount).ok_or("amount overflow")?;
            selection.selected.push(entry);
            selection.decoys.push(decoys);
        }
        if found >= needed {
            return Ok(selection);
        }
        let shortage = format!("insufficient HEAT: need {needed}, have {found}");
        Err(match scarce.len() {
            0 => shortage,
            _ => format!("{shortage}. {}", too_few_decoys(&scarce)),
        })
    }

    /// get_tx_proof: a "ProofV1" payment proof for one of our outgoing
    /// transactions (WalletLegacy::getTxProof format: "ProofV1" +
    /// base58(r*A) + base58(sig), with the tx hash as the message).
    pub async fn get_tx_proof(
        &self,
        tx_hash: &str,
        address: &str,
    ) -> std::result::Result<String, String> {
        let (recv_spend, recv_view) = fuego_crypto::parse_address(address)
            .ok_or_else(|| format!("invalid address: {}", address))?;
        let _ = &recv_spend;

        let key = format!("txs:{}", tx_hash);
        let serialized_hex = self
            .db
            .get(key.as_bytes())
            .ok()
            .flatten()
            .map(|b| String::from_utf8_lossy(&b).to_string())
            .ok_or_else(|| format!("transaction {} not found (only locally-sent txs are provable)", tx_hash))?;
        let serialized = hex::decode(&serialized_hex)
            .map_err(|e| format!("stored tx decode failed: {e}"))?;
        let prefix = fuego_sdk::serialization::parse_prefix_at(&serialized, &mut 0)
            .map_err(|e| format!("stored tx parse failed: {e}"))?;

        let view_secret = self.wallet.lock().unwrap().wallet_keys().view_secret;
        let (r, r_pub) = fuego_sdk::transaction_builder::recover_tx_secret(&prefix, &view_secret)
            .ok_or("this wallet's keys did not build that transaction")?;

        let d = fuego_crypto::ring::raw_scalarmult_key(&recv_view, &r)
            .ok_or("tx proof derivation failed")?;

        let tx_id = fuego_crypto::cn_fast_hash(&serialized);
        let sig = fuego_crypto::ring::generate_tx_proof(
            &tx_id,
            &r,
            &r_pub,
            &recv_view,
            &d,
            &mut rand::thread_rng(),
        )
        .ok_or("tx proof generation failed")?;

        let mut out = String::from("ProofV1");
        out.push_str(&fuego_crypto::cn_base58_encode(&d));
        out.push_str(&fuego_crypto::cn_base58_encode(&sig));
        Ok(out)
    }

    // ------------------------------------------------------------ API

    pub async fn address(&self) -> String {
        self.primary_address_string()
    }

    pub async fn balance(&self) -> u64 {
        self.wallet.lock().unwrap().balance().confirmed
    }

    pub async fn height(&self) -> u64 {
        self.wallet.lock().unwrap().height()
    }

    pub async fn balance_full(&self) -> Balance {
        self.wallet.lock().unwrap().balance()
    }

    /// HEAT and LP shares owned by this wallet, in atomic units.
    pub async fn hearth_balances(&self) -> HearthBalances {
        let wallet = self.wallet.lock().unwrap();
        let total = |entries: Vec<fuego_sdk::scanner::CommitmentEntry>| -> u64 {
            entries.iter().fold(0, |sum, entry| sum.saturating_add(entry.amount))
        };
        let (lp, heat): (Vec<_>, Vec<_>) =
            wallet.commitments().into_iter().partition(|c| c.term == DEPOSIT_TERM_LP);
        let heat_unlocked = total(wallet.heat_outputs());
        HearthBalances {
            heat_unlocked,
            heat_locked: total(heat) - heat_unlocked,
            lp_shares: total(lp),
        }
    }

    pub fn sync_status(&self) -> SyncStatus {
        let current_height = self.wallet.lock().unwrap().height();
        let target_height = self.daemon.node.status().target_height.saturating_sub(1).max(current_height);
        SyncStatus {
            current_height,
            target_height,
            is_syncing: current_height < target_height,
            last_sync_time: None,
        }
    }

    pub async fn get_transactions(&self, limit: usize) -> Vec<fuego_sdk::scanner::HistoryEntry> {
        self.wallet.lock().unwrap().get_transactions(limit)
    }

    pub async fn get_keypair(&self, index: u32) -> Keypair {
        self.wallet.lock().unwrap().get_keypair(index)
    }

    /// The wallet's next alias owner: the lowest k whose sub-address
    /// (0, ALIAS_MINOR_BASE + k) holds no output here and owns no alias on chain.
    /// Refused before block major version ALIAS_MIN_BLOCK_MAJOR.
    pub async fn next_alias_owner(&self) -> std::result::Result<(u32, String), String> {
        let info = self.daemon.get_info().await?;
        require_alias_era(info.block_major_version)?;
        let on_chain: std::collections::HashSet<String> =
            self.daemon.get_alias_owner_addresses().await?.into_iter().collect();
        let held = self.wallet.lock().unwrap().alias_owners_in_use();
        let mut k = 0u32;
        loop {
            if !held.contains(&k) {
                let address = self.alias_owner_string(k).ok_or("alias owner derivation failed")?;
                if !on_chain.contains(&address) {
                    return Ok((k, address));
                }
            }
            k = k.checked_add(1).ok_or("alias owner range exhausted")?;
        }
    }

    fn alias_owner_string(&self, k: u32) -> Option<String> {
        let (spend, view) = self.wallet.lock().unwrap().alias_owner(k)?;
        Some(fuego_crypto::make_address_with_prefix(&spend, &view, self.address_prefix()).0)
    }

    pub async fn register_alias(&self, _alias: &str, _fee: u64) -> Result<[u8; 32]> {
        let info = self.daemon.get_info().await.map_err(SdkError::Vault)?;
        require_alias_era(info.block_major_version).map_err(SdkError::Vault)?;
        Err(SdkError::Vault(
            "alias registration is not part of the transaction builder path (Phase 7)".into(),
        ))
    }

    pub async fn claim_afk_swap(
        &self,
        lock_id: &str,
        payout_address: &str,
        _taker_signature_hex: &str,
    ) -> Result<[u8; 32]> {
        let mut secret = self
            .afk_secrets
            .lock()
            .unwrap()
            .remove(lock_id)
            .ok_or_else(|| SdkError::Vault(format!("no AFK lock secret for {}", lock_id)))?;

        let total_locked = secret.amount + secret.amount * SWAP_FEE_RATE_BPS / SWAP_FEE_RATE_DIVISOR;
        let taker_net = secret.amount - secret.amount * SWAP_FEE_RATE_BPS / SWAP_FEE_RATE_DIVISOR;
        let taker_gross = taker_net + MINIMUM_FEE;
        let fee_pool_amount = total_locked.saturating_sub(taker_gross + MINIMUM_FEE);

        let mut dests: Vec<(String, u64)> = vec![(payout_address.to_string(), taker_gross)];
        if fee_pool_amount > 0 {
            if let Ok(info) = self.daemon.get_info().await {
                if !info.fee_address.is_empty() {
                    dests.push((info.fee_address, fee_pool_amount));
                }
            }
        }
        let tx_hash = self
            .send_transaction(&dests, MINIMUM_FEE, RING_MIXIN as u32)
            .await
            .map_err(SdkError::Vault)?;
        // Zeroize the adaptor secret now that it has been used.
        secret.secret.iter_mut().for_each(|b| *b = 0);
        secret.pre_sig.iter_mut().for_each(|b| *b = 0);
        let bytes = hex::decode(&tx_hash).map_err(|e| SdkError::Vault(e.to_string()))?;
        if bytes.len() != 32 {
            return Err(SdkError::Vault("unexpected tx hash length".into()));
        }
        let mut out = [0u8; 32];
        out.copy_from_slice(&bytes);
        Ok(out)
    }

    /// list_cds: rich CD objects matching the GUI model. The deposit list is
    /// derived from the local scanner state (finite-term HEAT commitments).
    /// Each entry reports ownership, term/maturity in blocks, and accrued
    /// interest estimated by the daemon (estimate_cd_yield), with a display
    /// friendly amount in HEAT atomic-to-decimal form.
    pub async fn list_cds(&self) -> Vec<serde_json::Value> {
        let height = self.wallet.lock().unwrap().height();
        let owner = self.address().await;
        let deposits: Vec<fuego_sdk::scanner::CommitmentEntry> = self
            .wallet
            .lock()
            .unwrap()
            .deposits()
            .into_iter()
            .filter(|d| d.has_global_index())
            .collect();

        let mut out = Vec::with_capacity(deposits.len());
        for d in deposits {
            let maturity_height = d.block_height.saturating_add(d.term as u64);
            let blocks_to_maturity = maturity_height.saturating_sub(height);
            let matured = blocks_to_maturity == 0 && height >= maturity_height;
            let interest = self
                .daemon
                .estimate_cd_yield(d.amount, d.block_height as u32, d.term)
                .await
                .map(|cd_yield| cd_yield.estimated_interest)
                .unwrap_or(0);
            let total = d.amount.saturating_add(interest);
            let rate_pct = if d.amount > 0 {
                interest as f64 / d.amount as f64 * 100.0
            } else {
                0.0
            };
            out.push(serde_json::json!({
                "cd_id": hex::encode(d.tx_hash),
                "owner": owner,
                "coin": "HEAT",
                "amount": Self::display_heat(d.amount),
                "interest_rate": format!("{:.2}", rate_pct),
                "maturity_height": maturity_height,
                "deposit_height": d.block_height,
                "accrued_interest": Self::display_heat(interest),
                "total_value": Self::display_heat(total),
                "blocks_to_maturity": blocks_to_maturity,
                "matured": matured,
                "for_sale": false,
            }));
        }
        out
    }

    /// Format an atomic HEAT amount as a human HEAT decimal (max 7 dp).
    fn display_heat(atomic: u64) -> String {
        let whole = atomic / COIN;
        let frac = atomic % COIN;
        if frac == 0 {
            return whole.to_string();
        }
        format!("{}.{:07}", whole, frac).trim_end_matches('0').to_string()
    }
}


#[cfg(test)]
mod tests {
    use super::*;

    /// t = 0x00..0x1f (32 bytes). Pinned digests computed independently:
    /// sha256(t)  = 630dcd2966c4336691125448bbb25b4ff412a49c732db2c8abc1b8581bd710dd
    /// keccak(t)  = 8ae1aa597fa146ebd3aa2ceddf360668dea5e526567e92b0321816a4e895bd2d
    const T: [u8; 32] = [
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c,
        0x0d, 0x0e, 0x0f, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19,
        0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f,
    ];

    #[test]
    fn hashlock_is_hash_of_secret_not_point() {
        // UTXO pairs use sha256(t).
        for pair in [3u8, 6, 8, 9, 10] {
            assert_eq!(
                afk_hash_lock(pair, &T),
                "630dcd2966c4336691125448bbb25b4ff412a49c732db2c8abc1b8581bd710dd"
            );
        }
        // SOL/ETH family use keccak256(t).
        for pair in [0u8, 1, 4, 5, 7, 11] {
            assert_eq!(
                afk_hash_lock(pair, &T),
                "8ae1aa597fa146ebd3aa2ceddf360668dea5e526567e92b0321816a4e895bd2d"
            );
        }
    }

    #[test]
    fn hashlock_never_equals_hash_of_adaptor_point() {
        // T_point = t*G must never be the hashlock input (the original bug).
        let mut p3 = fuego_crypto::ref10::GeP3::default();
        fuego_crypto::ref10::ge_scalarmult_base(&mut p3, &T);
        let mut point = [0u8; 32];
        fuego_crypto::ref10::ge_p3_tobytes(&mut point, &p3);
        let h_point_sha = {
            use sha2::Digest;
            hex::encode(sha2::Sha256::digest(point))
        };
        let h_point_keccak = hex::encode(fuego_crypto::cn_fast_hash(&point));
        let lock_sha = afk_hash_lock(9, &T);
        let lock_keccak = afk_hash_lock(0, &T);
        assert_ne!(lock_sha, h_point_sha);
        assert_ne!(lock_keccak, h_point_keccak);
        assert_ne!(lock_sha, lock_keccak);
    }
}

#[cfg(test)]
mod subaddress_service_tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "fuego-walletd-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn subaddresses_follow_suite_scheme_and_persist() {
        let dir = temp_dir("sub");
        let seed = [0x42u8; 32];
        {
            let svc = WalletService::new(seed, "http://127.0.0.1:1", dir.clone(), false).unwrap();
            let (i1, a1) = svc.create_subaddress().unwrap();
            let (i2, _) = svc.create_subaddress().unwrap();
            assert_eq!((i1, i2), (1, 2));

            let keys = svc.wallet.lock().unwrap().wallet_keys();
            let (spend, view) = fuego_crypto::parse_address(&a1).unwrap();
            let expect = fuego_crypto::derive_subaddress_keys(&keys.view_secret, &keys.spend_public, None, 0, 1).unwrap();
            assert_eq!(spend, expect.spend_public);
            assert_eq!(view, keys.view_public);
        }
        // Restart: the count survives, so indices keep increasing.
        let svc = WalletService::new(seed, "http://127.0.0.1:1", dir.clone(), false).unwrap();
        assert_eq!(svc.create_subaddress().unwrap().0, 3);
        let (subs, legacy) = svc.list_subaddresses();
        assert_eq!(subs.iter().map(|s| s.0).collect::<Vec<_>>(), vec![1, 2, 3]);
        assert!(legacy.is_empty());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn alias_registration_is_refused_before_block_major_12() {
        assert!(require_alias_era(11).is_err());
        assert!(require_alias_era(0).is_err());
        assert!(require_alias_era(12).is_ok());
        assert!(require_alias_era(13).is_ok());
    }

    #[test]
    fn alias_owners_start_at_the_base_and_never_collide_with_payment_subaddresses() {
        let dir = temp_dir("alias_owner");
        let svc = WalletService::new([9u8; 32], "http://127.0.0.1:1", dir.clone(), false).unwrap();
        let owner0 = svc.alias_owner_string(0).unwrap();
        let owner1 = svc.alias_owner_string(1).unwrap();
        let keys = svc.wallet.lock().unwrap().wallet_keys();
        let expect = fuego_crypto::derive_subaddress_keys(
            &keys.view_secret,
            &keys.spend_public,
            None,
            0,
            fuego_sdk::scanner::ALIAS_MINOR_BASE,
        )
        .unwrap();
        assert_eq!(fuego_crypto::parse_address(&owner0).unwrap().0, expect.spend_public);
        assert_ne!(owner0, owner1);
        for _ in 0..3 {
            let (_, payment) = svc.create_subaddress().unwrap();
            assert_ne!(payment, owner0);
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn legacy_registration_schedules_one_rescan() {
        let dir = temp_dir("legacy");
        let svc = WalletService::new([7u8; 32], "http://127.0.0.1:1", dir.clone(), false).unwrap();
        assert!(!matches!(svc.db.get(KEY_RESCAN), Ok(Some(_))), "fresh wallet: nothing to rescan");
        assert!(svc.register_legacy_subaddresses(&[1, 2]));
        assert!(matches!(svc.db.get(KEY_RESCAN), Ok(Some(_))));
        let _ = svc.db.remove(KEY_RESCAN);
        assert!(!svc.register_legacy_subaddresses(&[2, 1]), "already known");
        assert!(!matches!(svc.db.get(KEY_RESCAN), Ok(Some(_))));
        drop(svc);
        // Legacy indices survive a restart.
        let svc = WalletService::new([7u8; 32], "http://127.0.0.1:1", dir.clone(), false).unwrap();
        assert_eq!(svc.list_subaddresses().1.iter().map(|l| l.0).collect::<Vec<_>>(), vec![1, 2]);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn height_and_top_hash_are_stored_together() {
        let dir = temp_dir("persist");
        {
            let svc = WalletService::new([8u8; 32], "http://127.0.0.1:1", dir.clone(), false).unwrap();
            let engine = svc.sync_engine();
            // What sync_once does per block: advance both in memory, nothing on disk yet.
            {
                let wallet = svc.wallet.lock().unwrap();
                wallet.set_height(77);
                *svc.top.lock().unwrap() = Some([0xabu8; 32]);
            }
            assert!(svc.db.get(KEY_TOP_HASH).unwrap().is_none(), "hash not written ahead of the state");
            engine.persist_state();
        }
        let svc = WalletService::new([8u8; 32], "http://127.0.0.1:1", dir.clone(), false).unwrap();
        assert_eq!(svc.wallet.lock().unwrap().height(), 77);
        assert_eq!(svc.sync_engine().top_hash(), Some([0xabu8; 32]));

        svc.sync_engine().start_rescan();
        assert_eq!(svc.sync_engine().top_hash(), None);
        assert!(svc.db.get(KEY_TOP_HASH).unwrap().is_none());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn state_from_older_scan_rules_is_rescanned() {
        let dir = temp_dir("upgrade");
        {
            let svc = WalletService::new([9u8; 32], "http://127.0.0.1:1", dir.clone(), false).unwrap();
            // Simulate state written by an older walletd: scanned height, no version.
            svc.wallet.lock().unwrap().set_height(1234);
            svc.sync_engine().persist_state();
            let _ = svc.db.remove(KEY_SCAN_VERSION);
            let _ = svc.db.flush();
        }
        let svc = WalletService::new([9u8; 32], "http://127.0.0.1:1", dir.clone(), false).unwrap();
        assert!(matches!(svc.db.get(KEY_RESCAN), Ok(Some(_))));
        svc.sync_engine().start_rescan();
        assert_eq!(svc.wallet.lock().unwrap().height(), 0);
        let _ = std::fs::remove_dir_all(dir);
    }
}

#[cfg(test)]
mod hearth_tests {
    use super::*;
    use fuego_sdk::notes::{HEAT_NOTES, XFG_NOTES};
    use crate::mock_fuegod::MockFuegod;
    use serde_json::json;

    pub(super) fn service(url: &str, dir: &tempfile::TempDir) -> WalletService {
        WalletService::new([7u8; 32], url, dir.path().to_path_buf(), false).unwrap()
    }

    /// Oracle price 8 HEAT per XFG, pool spot deliberately different.
    fn oracle_replies(target: &str, body: &serde_json::Value) -> Option<serde_json::Value> {
        match target {
            "/amm_quote" => Some(json!({
                "status": "OK", "expected_output": 0, "price_impact_bps": 0, "fee": 0,
                "mint_output": body["input_amount"].as_u64()? * 8
            })),
            _ => None,
        }
    }

    #[tokio::test]
    async fn mint_takes_the_oracle_value_less_the_premium() {
        let fuegod = MockFuegod::start(oracle_replies).await;
        let dir = tempfile::tempdir().unwrap();
        let wallet = service(&fuegod.url, &dir);

        assert_eq!(
            wallet.estimate_minted_heat(1_000 * COIN).await.unwrap().amount,
            7_920 * COIN
        );
    }

    /// 8000 XFG / 1000 HEAT: selling 10 XFG nets 12_359_550 on the curve.
    fn pool_replies(target: &str, _: &serde_json::Value) -> Option<serde_json::Value> {
        (target == "/amm_pool_info").then(|| json!({
            "status": "OK", "reserve_xfg": 8_000 * COIN, "reserve_heat": 1_000 * COIN,
            "total_lp_shares": 1, "spot_price": 9_999_999
        }))
    }

    #[tokio::test]
    async fn swaps_declare_the_curve_output_and_refuse_what_consensus_would() {
        let fuegod = MockFuegod::start(pool_replies).await;
        let dir = tempfile::tempdir().unwrap();
        let wallet = service(&fuegod.url, &dir);
        let input = 10 * COIN;
        let net = amm_swap_net_output(input, 8_000 * COIN, 1_000 * COIN);
        assert_eq!(net, 12_359_550);

        assert_eq!(wallet.priced_swap(0, input, 12_300_000, false).await.unwrap(), 12_300_000);
        assert_eq!(wallet.priced_swap(0, input, 1, false).await.unwrap(), 12_200_000);
        assert_eq!(wallet.estimate_swap(true, input).await.unwrap().amount, 12_300_000);
        assert!(wallet.priced_swap(0, input, net, false).await.unwrap_err().contains("no whole notes"));
        assert!(wallet.priced_swap(1, COIN + 1, 1, false).await.unwrap_err().contains("0.01 HEAT"));
        assert!(wallet.priced_swap(0, input, net + 1, false).await.unwrap_err().contains("below min_output"));
        assert!(wallet.priced_swap(0, input, 0, false).await.unwrap_err().contains("min_output must be"));
        assert!(wallet.priced_swap(0, 3_500 * COIN, 1, false).await.unwrap_err().contains("per-block limit"));
    }

    #[tokio::test]
    async fn lp_remove_pays_the_share_of_the_reserves_or_refuses() {
        let fuegod = MockFuegod::start(|target, _| (target == "/amm_pool_info").then(|| json!({
            "status": "OK", "reserve_xfg": 800 * COIN, "reserve_heat": 100 * COIN,
            "total_lp_shares": 1_000, "spot_price": 1
        })))
        .await;
        let dir = tempfile::tempdir().unwrap();
        let wallet = service(&fuegod.url, &dir);

        assert_eq!(
            wallet.lp_remove_payout(100, 1, 1, false).await.unwrap(),
            (792 * COIN / 10, 99 * COIN / 10)
        );
        assert_eq!(
            wallet.lp_remove_payout(100, 80 * COIN, 1, false).await.unwrap(),
            (80 * COIN, 99 * COIN / 10)
        );
        assert!(wallet.lp_remove_payout(100, 80 * COIN + 1, 0, false).await.unwrap_err().contains("below minimum"));
        assert!(wallet.lp_remove_payout(1_001, 0, 0, false).await.unwrap_err().contains("share supply"));
    }

    fn heat_output(key_image: [u8; 32]) -> fuego_sdk::scanner::CommitmentEntry {
        fuego_sdk::scanner::CommitmentEntry {
            amount: 5 * COIN,
            commit_key: [1; 32],
            key_scalar: [2; 32],
            key_image,
            global_index: 3,
            tx_hash: [4; 32],
            output_position: 0,
            term: HEAT_TERM,
            block_height: 1,
            unlock_time: 0,
        }
    }

    fn built_transaction() -> fuego_sdk::transaction_builder::BuiltTransaction {
        fuego_sdk::transaction_builder::BuiltTransaction {
            tx: fuego_sdk::serialization::Transaction {
                prefix: fuego_sdk::serialization::TransactionPrefix {
                    version: 1,
                    unlock_time: 0,
                    inputs: Vec::new(),
                    outputs: Vec::new(),
                    extra: Vec::new(),
                },
                signatures: Vec::new(),
            },
            tx_hash: [9; 32],
            prefix_hash: [9; 32],
            serialized: vec![1],
        }
    }

    async fn spendable_heat_after_broadcast(daemon_status: &'static str) -> usize {
        let fuegod = MockFuegod::start(move |target, _| {
            (target == "/sendrawtransaction").then(|| json!({ "status": daemon_status }))
        })
        .await;
        let dir = tempfile::tempdir().unwrap();
        let wallet = service(&fuegod.url, &dir);
        {
            let guard = wallet.wallet.lock().unwrap();
            let mut snapshot = guard.snapshot_state();
            snapshot.commitments.push(heat_output([8; 32]));
            guard.restore_state(&snapshot);
        }
        let _ = wallet.broadcast_built(built_transaction(), vec![[8; 32]]).await;
        let spendable = wallet.wallet.lock().unwrap().heat_outputs().len();
        spendable
    }

    #[tokio::test]
    async fn the_wait_before_a_release_counts_from_the_send() {
        let fuegod = MockFuegod::start(|target, _| {
            (target == "/sendrawtransaction").then(|| json!({ "status": "OK" }))
        })
        .await;
        let dir = tempfile::tempdir().unwrap();
        let wallet = service(&fuegod.url, &dir);
        let before = unix_now();
        wallet.sync_engine().record_sent(&[9; 32], before - 1_000_000).unwrap();

        wallet.broadcast_built(built_transaction(), vec![[8; 32]]).await.unwrap();

        let sent = wallet.sync_engine().pending_since(&[9; 32], 0).unwrap();
        assert!((before..=unix_now()).contains(&sent), "{sent}");
    }

    #[tokio::test]
    async fn a_rejected_transaction_frees_its_inputs_and_nothing_else_does() {
        assert_eq!(spendable_heat_after_broadcast("Failed").await, 1);
        assert_eq!(spendable_heat_after_broadcast("OK").await, 0);
        assert_eq!(spendable_heat_after_broadcast("Not relayed").await, 0);
        assert_eq!(spendable_heat_after_broadcast("Rate limit exceeded").await, 0);
    }

    fn key_output(amount: u64) -> fuego_sdk::scanner::UtxoEntry {
        fuego_sdk::scanner::UtxoEntry {
            amount,
            output_key: [1; 32],
            secret_key: [2; 32],
            key_image: [3; 32],
            global_index: 4,
            tx_hash: [5; 32],
            output_position: 0,
            block_height: 1,
            unlock_time: 0,
        }
    }

    fn kv_string(name: &str, value: &[u8]) -> Vec<u8> {
        let mut kv = vec![name.len() as u8];
        kv.extend_from_slice(name.as_bytes());
        kv.push(10);
        kv.extend_from_slice(&((value.len() as u16) << 2 | 1).to_le_bytes());
        kv.extend_from_slice(value);
        kv
    }

    fn requested_amounts(request: &serde_json::Value) -> Vec<u64> {
        let raw = hex::decode(request.as_str().unwrap()).unwrap();
        let name = b"\x07amounts\x85";
        let start = raw.windows(name.len()).position(|w| w == name).unwrap() + name.len();
        let count = (raw[start] >> 2) as usize;
        let values = &raw[start + 1..][..count * 8];
        values.chunks(8).map(|v| u64::from_le_bytes(v.try_into().unwrap())).collect()
    }

    /// Decoys on real curve points: nine for whole XFG, one for other XFG amounts,
    /// seven for a 1 HEAT bill and nine for other HEAT.
    fn decoy_replies(target: &str, request: &serde_json::Value) -> Option<serde_json::Value> {
        const DOCUMENT: [u8; 10] = [0x01, 0x11, 0x01, 0x01, 0x01, 0x01, 0x02, 0x01, 0x01, 2 << 2];
        let point = |n: u8| {
            fuego_crypto::ring::secret_key_to_public_key(&fuego_crypto::ring::hash_to_scalar(&[n]))
        };
        let mut kv = DOCUMENT.to_vec();
        kv.extend(kv_string("status", b"OK"));
        match target {
            "/getrandom_commitment_outs.bin" => {
                let raw = request.as_str().unwrap();
                let one_heat_bill = hex::encode(COIN.to_le_bytes());
                let end = if raw.contains(&one_heat_bill) { 107 } else { 109u8 };
                let outs: Vec<u8> = (100..end)
                    .flat_map(|n| [(n as u32).to_le_bytes().to_vec(), point(n).to_vec()].concat())
                    .collect();
                kv.extend(kv_string("outs", &outs));
            }
            "/getrandom_outs.bin" => {
                let amounts = requested_amounts(request);
                kv.extend_from_slice(b"\x04outs");
                kv.extend_from_slice(&[0x80 | 12, (amounts.len() as u8) << 2]);
                for (group, amount) in amounts.iter().enumerate() {
                    let first = 100 + 10 * group as u8;
                    let count = if amount % COIN == 0 { 9 } else { 1 };
                    let outs: Vec<u8> = (first..first + count)
                        .flat_map(|n| [(n as u64).to_le_bytes().to_vec(), point(n).to_vec()].concat())
                        .collect();
                    kv.push(2 << 2);
                    kv.extend_from_slice(b"\x06amount");
                    kv.push(5);
                    kv.extend_from_slice(&amount.to_le_bytes());
                    kv.extend(kv_string("outs", &outs));
                }
            }
            _ => return None,
        }
        Some(json!({ "kv_hex": hex::encode(kv) }))
    }

    fn owned_key(tag: &[u8]) -> ([u8; 32], [u8; 32], [u8; 32]) {
        let secret = fuego_crypto::ring::hash_to_scalar(tag);
        let public = fuego_crypto::ring::secret_key_to_public_key(&secret);
        (public, secret, fuego_crypto::ring::generate_key_image(&public, &secret))
    }

    /// A mainnet wallet with one 20 XFG output and these HEAT outputs.
    async fn funded_wallet(heat: &[u64], dir: &tempfile::TempDir) -> (WalletService, MockFuegod) {
        funded_wallet_at(1_200_000, &[20 * COIN], heat, dir).await
    }

    async fn funded_wallet_at(
        next_height: u64,
        xfg: &[u64],
        heat: &[u64],
        dir: &tempfile::TempDir,
    ) -> (WalletService, MockFuegod) {
        let fuegod = MockFuegod::start(move |target, body| match target {
            "/getheight" => Some(json!({ "status": "OK", "height": next_height })),
            "/sendrawtransaction" => Some(json!({ "status": "OK" })),
            _ => decoy_replies(target, body),
        })
        .await;
        let wallet = service(&fuegod.url, dir);
        {
            let guard = wallet.wallet.lock().unwrap();
            let mut snapshot = guard.snapshot_state();
            for (n, amount) in xfg.iter().enumerate() {
                let (output_key, secret_key, key_image) = owned_key(&[b'x', n as u8]);
                snapshot.utxos.push(fuego_sdk::scanner::UtxoEntry {
                    output_key,
                    secret_key,
                    key_image,
                    ..key_output(*amount)
                });
            }
            for (n, amount) in heat.iter().enumerate() {
                let (commit_key, key_scalar, key_image) = owned_key(&[b'h', n as u8]);
                snapshot.commitments.push(fuego_sdk::scanner::CommitmentEntry {
                    amount: *amount,
                    commit_key,
                    key_scalar,
                    ..heat_output(key_image)
                });
            }
            guard.restore_state(&snapshot);
        }
        (wallet, fuegod)
    }

    fn broadcast_prefix(fuegod: &MockFuegod) -> fuego_sdk::serialization::TransactionPrefix {
        let sent = fuegod.requests();
        let request = sent.iter().find(|r| r.target == "/sendrawtransaction").unwrap();
        let raw = hex::decode(request.body["tx_as_hex"].as_str().unwrap()).unwrap();
        fuego_sdk::serialization::parse_prefix_at(&raw, &mut 0).unwrap()
    }

    fn ring_sizes(prefix: &fuego_sdk::serialization::TransactionPrefix) -> Vec<usize> {
        use fuego_sdk::serialization::TxInput;
        let ring = |input: &TxInput| match input {
            TxInput::Key(k) => k.offsets.len(),
            TxInput::CommitmentSpend(c) => c.offsets.len(),
            TxInput::Unsupported(tag) => panic!("input tag {tag}"),
        };
        prefix.inputs.iter().map(ring).collect()
    }

    pub(super) fn payment_to(
        wallet: &WalletService,
        amounts: &[u64],
    ) -> (Vec<fuego_sdk::serialization::TxOutput>, Vec<u8>) {
        let keys = wallet.wallet.lock().unwrap().wallet_keys();
        let tx_secret = fuego_crypto::ring::hash_to_scalar(format!("coinbase {amounts:?}").as_bytes());
        let tx_public = fuego_crypto::ring::secret_key_to_public_key(&tx_secret);
        let derivation = fuego_crypto::generate_key_derivation(
            &fuego_crypto::PublicKey(keys.view_public),
            &tx_secret,
        )
        .unwrap();
        let outputs = amounts
            .iter()
            .enumerate()
            .map(|(n, amount)| fuego_sdk::serialization::TxOutput {
                amount: *amount,
                target: fuego_sdk::serialization::OutputTarget::Key(
                    fuego_crypto::derive_public_key(&derivation, n as u64, &keys.spend_public)
                        .unwrap()
                        .0,
                ),
            })
            .collect();
        (outputs, [&[1u8][..], &tx_public].concat())
    }

    /// A version 1 block whose miner transaction holds these outputs.
    pub(super) fn block_paying(
        outputs: Vec<fuego_sdk::serialization::TxOutput>,
        extra: Vec<u8>,
        unlock_time: u8,
    ) -> Vec<u8> {
        let after_inputs = fuego_sdk::serialization::serialize_prefix(
            &fuego_sdk::serialization::TransactionPrefix {
                version: 1,
                unlock_time: 0,
                inputs: Vec::new(),
                outputs,
                extra,
            },
        )[3..]
            .to_vec();
        let header = [0u8; 39];
        [&[1][..], &header[..38], &[1, unlock_time, 1, 0xff, 1], &after_inputs].concat()
    }

    /// A node with `height` blocks that answers a sync request with these ones.
    pub(super) fn chain_reply(
        target: &str,
        body: &serde_json::Value,
        start: u64,
        blocks: &[([u8; 32], Vec<u8>)],
        height: u64,
    ) -> Option<serde_json::Value> {
        const HEADER: [u8; 9] = [0x01, 0x11, 0x01, 0x01, 0x01, 0x01, 0x02, 0x01, 0x01];
        let number = |name: &str, value: u64| {
            [&[name.len() as u8][..], name.as_bytes(), &[5], &value.to_le_bytes()].concat()
        };
        let array = |name: &str, element: u8, count: u8| {
            [&[name.len() as u8][..], name.as_bytes(), &[0x80 | element, count << 2]].concat()
        };
        let kv = match target {
            "/getinfo" => {
                return Some(json!({
                    "height": height, "difficulty": 1, "tx_count": 0, "tx_pool_size": 0,
                    "incoming_connections_count": 0, "outgoing_connections_count": 0,
                    "last_block_timestamp": 0, "last_block_reward": 0, "top_block_hash": "",
                    "status": "OK", "version": "",
                }))
            }
            "/json_rpc" if body["method"] == "on_getblockhash" => {
                return Some(json!({ "result": hex::encode([0u8; 32]) }))
            }
            "/queryblockslite.bin" => {
                let mut kv = [
                    &HEADER[..],
                    &[5 << 2],
                    &kv_string("status", b"OK"),
                    &number("startHeight", start),
                    &number("currentHeight", height - 1),
                    &number("fullOffset", 0),
                    &array("items", 12, blocks.len() as u8),
                ]
                .concat();
                for (id, block) in blocks {
                    kv.push(2 << 2);
                    kv.extend(kv_string("blockId", id));
                    kv.extend(kv_string("block", block));
                }
                kv
            }
            "/get_o_indexes.bin" => [
                &HEADER[..],
                &[2 << 2],
                &kv_string("status", b"OK"),
                &array("o_indexes", 5, 2),
                &0u64.to_le_bytes(),
                &9u64.to_le_bytes(),
            ]
            .concat(),
            _ => return None,
        };
        Some(json!({ "kv_hex": hex::encode(kv) }))
    }

    /// Syncs one block that pays the wallet 2 and 3 XFG as its miner.
    async fn mined_wallet(unlock_time: u8) -> (WalletService, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let (outputs, extra) =
            payment_to(&service("http://127.0.0.1:1", &dir), &[2 * COIN, 3 * COIN]);
        let block = block_paying(outputs, extra, unlock_time);
        let fuegod =
            MockFuegod::start(move |target, body| {
                chain_reply(target, body, 50, &[([7; 32], block.clone())], 51)
            })
            .await;
        let dir = tempfile::tempdir().unwrap();
        let wallet = service(&fuegod.url, &dir);
        wallet.sync_once().await.unwrap();
        (wallet, dir)
    }

    #[tokio::test]
    async fn mined_coins_are_found_and_the_first_output_of_an_amount_is_spendable() {
        let (wallet, _dir) = mined_wallet(51).await;
        assert_eq!(wallet.balance_full().await.confirmed, 5 * COIN);
        let guard = wallet.wallet.lock().unwrap();
        let indices: Vec<u32> = guard.utxos().iter().map(|u| u.global_index).collect();
        assert_eq!(indices, [0, 9]);
        let selected = guard.select_for_send(5 * COIN, &Default::default(), OutputRules::Notes, &mut rand::thread_rng()).unwrap();
        assert_eq!(selected.len(), 2, "both outputs, index 0 included");
        guard.reserve_pending(&[selected[0].key_image]);
        let balance = guard.balance();
        assert_eq!(balance.pending, selected[0].amount);
        assert_eq!(balance.confirmed + balance.pending, 5 * COIN);
    }

    #[tokio::test]
    async fn mined_coins_stay_out_of_reach_until_they_unlock() {
        let (wallet, _dir) = mined_wallet(52).await;
        let balance = wallet.balance_full().await;
        assert_eq!((balance.confirmed, balance.immature), (0, 5 * COIN));
        let guard = wallet.wallet.lock().unwrap();
        assert!(guard.select_for_send(COIN, &Default::default(), OutputRules::Notes, &mut rand::thread_rng()).is_err());
        assert!(guard.spendable_utxos().is_empty(), "a sweep must not pick them either");
    }

    #[tokio::test]
    async fn an_output_without_decoys_does_not_block_a_send() {
        let dir = tempfile::tempdir().unwrap();
        let scarce = 2_000_000;
        let odd = 13_710_001;
        let (wallet, fuegod) =
            funded_wallet_at(1_200_000, &[1_622, odd, scarce, 2 * COIN, 20 * COIN], &[], &dir).await;
        let own = wallet.primary_address_string();
        wallet.send_transaction(&[(own.clone(), 21 * COIN)], MINIMUM_FEE, 0).await.unwrap();
        let prefix = broadcast_prefix(&fuegod);
        let mut spent: Vec<u64> = prefix.inputs.iter().map(|i| i.amount()).collect();
        spent.sort_unstable();
        assert_eq!(spent, [2 * COIN, 20 * COIN]);
        let asked: Vec<u64> = fuegod
            .requests()
            .iter()
            .filter(|r| r.target == "/getrandom_outs.bin")
            .flat_map(|r| requested_amounts(&hex::encode(&r.raw).into()))
            .collect();
        assert!(asked.contains(&scarce) && !asked.contains(&odd), "{asked:?}");

        let refused = wallet.send_transaction(&[(own, COIN)], MINIMUM_FEE, 0).await.unwrap_err();
        assert!(refused.contains("1.3710001"), "{refused}");
    }

    #[tokio::test]
    async fn absurd_amounts_from_a_node_do_not_wrap_the_balance() {
        let dir = tempfile::tempdir().unwrap();
        let huge = [u64::MAX, COIN];
        let (wallet, _fuegod) = funded_wallet_at(1_200_000, &huge, &huge, &dir).await;
        assert_eq!(wallet.balance_full().await.confirmed, u64::MAX);
        assert_eq!(wallet.hearth_balances().await.heat_unlocked, u64::MAX);
    }

    #[tokio::test]
    async fn a_sweep_reports_the_outputs_it_could_not_move() {
        let dir = tempfile::tempdir().unwrap();
        let (wallet, fuegod) =
            funded_wallet_at(1_200_000, &[2_000_000, 2 * COIN, 20 * COIN], &[], &dir).await;
        let own = wallet.primary_address_string();
        let (tx, remaining) = wallet.sweep_all_to(&own).await.unwrap();
        assert!(tx.is_some());
        assert_eq!(broadcast_prefix(&fuegod).inputs.len(), 2);
        assert_eq!(remaining, 1);
    }

    #[tokio::test]
    async fn inputs_of_one_amount_get_their_own_decoys() {
        use fuego_sdk::serialization::TxInput;
        let dir = tempfile::tempdir().unwrap();
        let (wallet, fuegod) =
            funded_wallet_at(1_200_000, &[2 * COIN, 2 * COIN], &[], &dir).await;
        let own = wallet.primary_address_string();
        wallet.send_transaction(&[(own, 3 * COIN)], MINIMUM_FEE, 0).await.unwrap();
        let decoys: Vec<std::collections::HashSet<u64>> = broadcast_prefix(&fuegod)
            .inputs
            .iter()
            .map(|input| {
                let TxInput::Key(key) = input else { panic!("XFG input expected") };
                let members = key.offsets.iter().scan(0u64, |index, offset| {
                    *index += *offset as u64;
                    Some(*index)
                });
                members.filter(|index| *index >= 100).collect()
            })
            .collect();
        assert_eq!(decoys.len(), 2);
        assert!(decoys[0].is_disjoint(&decoys[1]), "{decoys:?}");
    }

    #[tokio::test]
    async fn lp_shares_are_neither_heat_nor_a_certificate() {
        let dir = tempfile::tempdir().unwrap();
        let wallet = service("http://127.0.0.1:1", &dir);
        {
            let guard = wallet.wallet.lock().unwrap();
            let mut snapshot = guard.snapshot_state();
            for (n, term) in [HEAT_TERM, HEAT_TERM, DEPOSIT_MIN_TERM, DEPOSIT_TERM_LP].iter().enumerate() {
                let mut entry = heat_output([n as u8; 32]);
                entry.amount = 10u64.pow(n as u32);
                entry.term = *term;
                snapshot.commitments.push(entry);
            }
            guard.restore_state(&snapshot);
            guard.reserve_pending(&[[1; 32]]);
        }
        assert_eq!(
            wallet.hearth_balances().await,
            HearthBalances { heat_unlocked: 1, heat_locked: 110, lp_shares: 1000 }
        );
        let certificates = wallet.wallet.lock().unwrap().deposits();
        assert_eq!(certificates.len(), 1);
        assert_eq!(certificates[0].term, DEPOSIT_MIN_TERM);
    }

    #[tokio::test]
    async fn a_heat_send_moves_notes_and_pays_its_fee_in_xfg() {
        use fuego_sdk::serialization::TxInput;
        let dir = tempfile::tempdir().unwrap();
        let (wallet, fuegod) = funded_wallet(&[COIN, 10 * COIN], &dir).await;

        wallet.send_heat(&wallet.primary_address_string(), 7 * COIN + 5 * COIN / 10).await.unwrap();

        let prefix = broadcast_prefix(&fuegod);
        assert_eq!(ring_sizes(&prefix), [9, 9]);
        let amount_in = |heat: bool| -> u64 {
            let wanted = |i: &&TxInput| matches!(i, TxInput::CommitmentSpend(_)) == heat;
            prefix.inputs.iter().filter(wanted).map(|i| i.amount()).sum()
        };
        assert_eq!(amount_in(true), 10 * COIN, "the scarce note stays");
        assert_eq!(heat_out(&prefix).iter().sum::<u64>(), 10 * COIN);
        assert_v11_shape(&prefix, 0);

        let own = wallet.primary_address_string();
        let refused = wallet.send_heat(&own, COIN).await.unwrap_err();
        assert!(refused.ends_with(": 1.0000000"), "{refused}");
    }

    #[tokio::test]
    async fn a_heat_send_joins_as_few_notes_as_it_can() {
        let dir = tempfile::tempdir().unwrap();
        let held: Vec<u64> = [vec![3_000_000; 9], vec![30_000_000]].concat();
        let (wallet, fuegod) = funded_wallet(&held, &dir).await;
        wallet.send_heat(&wallet.primary_address_string(), 27_000_000).await.unwrap();
        assert_eq!(ring_sizes(&broadcast_prefix(&fuegod)), [9, 9], "one HEAT note and one for the fee");
    }

    #[tokio::test]
    async fn mainnet_sends_never_ask_for_fewer_than_eight_decoys() {
        for requested in [0, 1, 4, 7] {
            let dir = tempfile::tempdir().unwrap();
            let (wallet, fuegod) = funded_wallet(&[], &dir).await;
            let own = wallet.primary_address_string();
            wallet.send_transaction(&[(own, COIN)], MINIMUM_FEE, requested).await.unwrap();
            assert_eq!(ring_sizes(&broadcast_prefix(&fuegod)), [9], "requested {requested}");
        }
        let dir = tempfile::tempdir().unwrap();
        let (wallet, fuegod) = funded_wallet(&[], &dir).await;
        wallet.create_afk_lock(COIN, 24, 1).await.unwrap();
        assert_eq!(ring_sizes(&broadcast_prefix(&fuegod)), [9], "swap lock");
    }

    /// Extra tags are the transaction key (0x01, 32 bytes) and then this one.
    fn carries_janus_base(prefix: &fuego_sdk::serialization::TransactionPrefix) -> bool {
        match prefix.extra.get(33) {
            None => false,
            Some(tag) => {
                assert_eq!((*tag, prefix.extra[34], prefix.extra.len()), (0x09, 1, 67));
                true
            }
        }
    }

    #[tokio::test]
    async fn sends_carry_a_janus_base_from_the_first_block_that_accepts_it() {
        for (next_height, expected) in [(1_111_111, false), (1_111_112, true)] {
            let dir = tempfile::tempdir().unwrap();
            let (wallet, fuegod) = funded_wallet_at(next_height, &[20 * COIN], &[], &dir).await;
            let own = wallet.primary_address_string();
            wallet.send_transaction(&[(own, COIN)], MINIMUM_FEE, 0).await.unwrap();
            assert_eq!(carries_janus_base(&broadcast_prefix(&fuegod)), expected, "{next_height}");
        }
        assert!(SendRules::at(31, true).janus_base && !SendRules::at(30, true).janus_base);
    }

    #[tokio::test]
    async fn a_sent_transaction_is_provable_to_its_recipient() {
        let dir = tempfile::tempdir().unwrap();
        let wallet = service("http://127.0.0.1:1", &dir);
        let recipient = wallet.primary_address_string();
        let built = {
            let guard = wallet.wallet.lock().unwrap();
            let (output_key, secret_key, key_image) = owned_key(b"input");
            let input = fuego_sdk::scanner::UtxoEntry {
                output_key,
                secret_key,
                key_image,
                ..key_output(20 * COIN)
            };
            guard
                .build_with_selection(
                    &[input],
                    &[(fuego_sdk::Address(recipient.clone()), 10 * COIN)],
                    MINIMUM_FEE,
                    0,
                    &[Vec::new()],
                    SendRules { outputs: OutputRules::Notes, janus_base: false },
                    &mut rand::thread_rng(),
                )
                .unwrap()
        };
        let id = hex::encode(built.tx_hash);
        wallet
            .db
            .insert(format!("txs:{id}").as_bytes(), hex::encode(&built.serialized).as_bytes())
            .unwrap();

        let proof = wallet.get_tx_proof(&id, &recipient).await.unwrap();

        let encoded = proof.strip_prefix("ProofV1").unwrap();
        let (derivation, signature) = encoded.split_at(fuego_crypto::cn_base58_encode(&[0; 32]).len());
        let decode = |part: &str| fuego_crypto::cn_base58_decode(part).unwrap();
        let carried = fuego_sdk::serialization::parse_extra_pubkey(&built.tx.prefix.extra).unwrap();
        let (_, view) = fuego_crypto::parse_address(&recipient).unwrap();
        assert!(fuego_crypto::ring::check_tx_proof(
            &built.tx_hash,
            &carried,
            &view,
            &decode(derivation).try_into().unwrap(),
            &decode(signature).try_into().unwrap(),
        ));
    }

    #[tokio::test]
    async fn hearth_rings_meet_the_mainnet_minimum() {
        let fuegod = MockFuegod::start(|target, body| pool_replies(target, body).or_else(|| decoy_replies(target, body))).await;
        let dir = tempfile::tempdir().unwrap();
        let wallet = service(&fuegod.url, &dir);
        {
            let guard = wallet.wallet.lock().unwrap();
            let mut snapshot = guard.snapshot_state();
            snapshot.utxos.push(key_output(20 * COIN));
            snapshot.commitments.push(fuego_sdk::scanner::CommitmentEntry { amount: 3 * COIN, ..heat_output([8; 32]) });
            guard.restore_state(&snapshot);
        }

        let _ = wallet.amm_swap(0, 10 * COIN, 1, false).await;
        let _ = wallet.amm_swap(1, 3 * COIN, 1, false).await;

        let sent = fuegod.requests();
        let asked = |target: &str, body: Vec<u8>| sent.iter().any(|r| r.target == target && r.raw == body);
        assert!(asked(
            "/getrandom_outs.bin",
            fuego_sdk::serialization::get_random_outs_request(&[20 * COIN], 9)
        ));
        assert!(asked(
            "/getrandom_commitment_outs.bin",
            fuego_sdk::serialization::get_random_commitment_outs_request(3 * COIN, 9, 0, HEAT_TERM)
        ));
    }

    /// A KV reply carrying `count` commitment outputs.
    fn commitment_outs_reply(count: u8) -> serde_json::Value {
        let mut kv = vec![0x01, 0x11, 0x01, 0x01, 0x01, 0x01, 0x02, 0x01, 0x01, 2 << 2];
        for (name, value) in [("status", b"OK".to_vec()), ("outs", vec![count; 36 * count as usize])] {
            kv.push(name.len() as u8);
            kv.extend_from_slice(name.as_bytes());
            kv.push(10);
            kv.extend_from_slice(&((value.len() as u16) << 2 | 1).to_le_bytes());
            kv.extend_from_slice(&value);
        }
        json!({ "kv_hex": hex::encode(kv) })
    }

    async fn largest_note_with(outputs_up_to: u64) -> u64 {
        let fuegod = MockFuegod::start(move |target, request| {
            let raw = request.as_str().unwrap_or_default().to_string();
            let known = |note: &u64| *note <= outputs_up_to && raw.contains(&hex::encode(note.to_le_bytes()));
            (target == "/getrandom_commitment_outs.bin")
                .then(|| commitment_outs_reply(if HEAT_NOTES.iter().any(known) { 64 } else { 63 }))
        })
        .await;
        let dir = tempfile::tempdir().unwrap();
        service(&fuegod.url, &dir).largest_open_heat_note().await.unwrap()
    }

    #[tokio::test]
    async fn a_larger_heat_note_opens_once_the_previous_one_has_64_outputs() {
        assert_eq!(largest_note_with(30_000_000).await, 100_000_000);
        assert_eq!(largest_note_with(100_000_000).await, 300_000_000);
        assert_eq!(largest_note_with(HEAT_NOTES[0]).await, HEAT_NOTES[0]);
    }

    /// Decoys for everything but LP shares, of which the wallet holds the only output.
    async fn hearth_wallet(dir: &tempfile::TempDir) -> (WalletService, MockFuegod) {
        let lp_amount = hex::encode(LONE_LP_SHARES.to_le_bytes());
        let fuegod = MockFuegod::start(move |target, body| match target {
            "/getheight" => Some(json!({ "status": "OK", "height": 1_200_000 })),
            "/sendrawtransaction" => Some(json!({ "status": "OK" })),
            "/amm_pool_info" => Some(json!({
                "status": "OK", "reserve_xfg": 8_000 * COIN, "reserve_heat": 1_000 * COIN,
                "total_lp_shares": 1_000 * LONE_LP_SHARES, "spot_price": 9_999_999
            })),
            "/getrandom_commitment_outs.bin" if body.as_str().unwrap().contains(&lp_amount) => {
                Some(commitment_outs_reply(0))
            }
            _ => decoy_replies(target, body).or_else(|| oracle_replies(target, body)),
        })
        .await;
        let wallet = service(&fuegod.url, dir);
        {
            let guard = wallet.wallet.lock().unwrap();
            let mut snapshot = guard.snapshot_state();
            let (output_key, secret_key, key_image) = owned_key(b"xfg");
            snapshot.utxos.push(fuego_sdk::scanner::UtxoEntry { output_key, secret_key, key_image, ..key_output(30 * COIN) });
            for (tag, amount, term) in [(b"heat", 10 * COIN, HEAT_TERM), (b"lpsh", LONE_LP_SHARES, DEPOSIT_TERM_LP)] {
                let (commit_key, key_scalar, key_image) = owned_key(tag);
                snapshot.commitments.push(fuego_sdk::scanner::CommitmentEntry {
                    amount,
                    term,
                    commit_key,
                    key_scalar,
                    ..heat_output(key_image)
                });
            }
            guard.restore_state(&snapshot);
        }
        (wallet, fuegod)
    }

    const LONE_LP_SHARES: u64 = 987_654;

    /// suite's v11 rules for a transaction's own shape: whole notes and enough fee
    /// for its outputs. `xfg_moved` is the XFG the pool or the burn takes, negative
    /// where the pool pays it out.
    fn assert_v11_shape(prefix: &fuego_sdk::serialization::TransactionPrefix, xfg_moved: i64) {
        use fuego_sdk::serialization::{OutputTarget, TxInput};
        let xfg_in: u64 =
            prefix.inputs.iter().filter(|i| matches!(i, TxInput::Key(_))).map(|i| i.amount()).sum();
        let mut xfg_out = 0;
        for output in &prefix.outputs {
            match &output.target {
                OutputTarget::Key(_) => {
                    assert!(XFG_NOTES.contains(&output.amount), "{}", output.amount);
                    xfg_out += output.amount;
                }
                OutputTarget::Commitment(c) if c.term == HEAT_TERM => {
                    assert!(HEAT_NOTES.contains(&output.amount), "{}", output.amount)
                }
                _ => {}
            }
        }
        let fee = xfg_in as i64 - xfg_out as i64 - xfg_moved;
        let least = OutputRules::Notes.minimum_fee(prefix.outputs.len()) as i64;
        assert!((least..least + 30_000).contains(&fee), "{fee} for {} outputs", prefix.outputs.len());
    }

    fn heat_out(prefix: &fuego_sdk::serialization::TransactionPrefix) -> Vec<u64> {
        use fuego_sdk::serialization::OutputTarget;
        let is_heat = |t: &OutputTarget| matches!(t, OutputTarget::Commitment(c) if c.term == HEAT_TERM);
        prefix.outputs.iter().filter(|o| is_heat(&o.target)).map(|o| o.amount).collect()
    }

    #[tokio::test]
    async fn a_mint_makes_at_least_sixteen_notes() {
        let dir = tempfile::tempdir().unwrap();
        let (wallet, fuegod) = hearth_wallet(&dir).await;
        let burned = 2 * COIN + 1;
        let heat = wallet.estimate_minted_heat(burned).await.unwrap().amount;
        assert_eq!(heat, 158_400_000);
        wallet.mint_heat(burned, Confirmed { minimum: heat, accept_single_node: false }).await.unwrap();

        let prefix = broadcast_prefix(&fuegod);
        assert_v11_shape(&prefix, burned as i64);
        assert_eq!(heat_out(&prefix).iter().sum::<u64>(), heat);
        assert!(heat_out(&prefix).len() >= 16);
    }

    #[tokio::test]
    async fn swaps_and_liquidity_pay_out_and_change_in_notes() {
        let dir = tempfile::tempdir().unwrap();
        let (wallet, fuegod) = hearth_wallet(&dir).await;
        wallet.amm_swap(0, 10 * COIN, 12_000_000, false).await.unwrap();
        assert_v11_shape(&broadcast_prefix(&fuegod), 10 * COIN as i64);
        assert_eq!(heat_out(&broadcast_prefix(&fuegod)).iter().sum::<u64>(), 12_200_000);

        let dir = tempfile::tempdir().unwrap();
        let (wallet, fuegod) = hearth_wallet(&dir).await;
        let paid = wallet.priced_swap(1, COIN, 1, false).await.unwrap();
        wallet.amm_swap(1, COIN, 1, false).await.unwrap();
        let prefix = broadcast_prefix(&fuegod);

        assert_v11_shape(&prefix, -(paid as i64));
        assert_eq!(heat_out(&prefix).iter().sum::<u64>(), 9 * COIN);

        let dir = tempfile::tempdir().unwrap();
        let (wallet, fuegod) = hearth_wallet(&dir).await;
        let any = Confirmed { minimum: 1, accept_single_node: false };
        wallet.lp_add(8 * COIN, COIN, any).await.unwrap();
        let prefix = broadcast_prefix(&fuegod);
        assert_v11_shape(&prefix, 8 * COIN as i64);
        assert_eq!(heat_out(&prefix).iter().sum::<u64>(), 9 * COIN);
        assert!(wallet.lp_add(8 * COIN, COIN + 1, any).await.unwrap_err().contains("0.01 HEAT"));
    }

    #[tokio::test]
    async fn the_only_liquidity_position_of_its_size_can_be_withdrawn_on_mainnet() {
        let dir = tempfile::tempdir().unwrap();
        let (wallet, fuegod) = hearth_wallet(&dir).await;
        let (xfg, heat) = wallet.lp_remove_payout(LONE_LP_SHARES, 1, 1, false).await.unwrap();
        wallet.lp_remove(LONE_LP_SHARES, 1, 1, false).await.unwrap();
        let prefix = broadcast_prefix(&fuegod);
        assert_eq!(ring_sizes(&prefix), [1]);
        assert_v11_shape(&prefix, -(xfg as i64));
        assert_eq!(heat_out(&prefix).iter().sum::<u64>(), heat);
    }

    #[tokio::test]
    async fn a_send_is_shaped_for_the_rules_of_its_height() {
        let at = |next_height, amounts: Vec<u64>, sent| async move {
            let dir = tempfile::tempdir().unwrap();
            let (wallet, fuegod) = funded_wallet_at(next_height, &amounts, &[], &dir).await;
            let own = wallet.primary_address_string();
            let result = wallet.send_transaction(&[(own, sent)], 0, 0).await;
            result.map(|_| broadcast_prefix(&fuegod))
        };
        let digits = at(1_110_931, vec![20 * COIN], 12_345_678).await.unwrap();
        let out: Vec<u64> = digits.outputs.iter().map(|o| o.amount).collect();
        assert!(out.contains(&678), "{out:?}");
        assert_eq!(out.iter().sum::<u64>(), 20 * COIN - MINIMUM_FEE);

        assert_v11_shape(&at(1_110_932, vec![20 * COIN], 12_345_000).await.unwrap(), 0);
        let refused = at(1_110_932, vec![20 * COIN], 12_345_678).await.unwrap_err();
        assert!(refused.contains("0.0001 XFG"), "{refused}");
    }

    #[test]
    fn the_inputs_for_a_payment_cover_a_fee_for_all_its_outputs() {
        let [with_change, bare] = XfgNeed::hearth(5 * COIN, 40).totals(OutputRules::Notes).unwrap();
        assert_eq!(bare, 5 * COIN + 40_000);
        assert!(with_change > bare);
        assert_eq!(XfgNeed::hearth(0, 1).totals(OutputRules::Notes).unwrap()[1], MINIMUM_FEE);
        assert!(XfgNeed::hearth(u64::MAX, 0).totals(OutputRules::Notes).is_err());
    }

    #[tokio::test]
    async fn everything_but_the_minimum_fee_can_be_sent() {
        let dir = tempfile::tempdir().unwrap();
        let (wallet, fuegod) = funded_wallet_at(1_200_000, &[20 * COIN], &[], &dir).await;
        let own = wallet.primary_address_string();
        let whole = 20 * COIN - 20_000;
        wallet.send_transaction(&[(own, whole)], 0, 0).await.unwrap();
        let prefix = broadcast_prefix(&fuegod);
        assert_v11_shape(&prefix, 0);
        assert!(prefix.outputs.iter().map(|o| o.amount).sum::<u64>() >= whole);
    }
}
