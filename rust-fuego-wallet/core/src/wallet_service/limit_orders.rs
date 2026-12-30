//! Hearth limit orders. Each order is owned by its own one-time keys
//! (`fuego_sdk::limit_order`), so the chain never links it to the wallet.

use fuego_sdk::limit_order::{derive_limit_order_keys, is_own_limit_order, OrderDeposit, OrderSpend};
use fuego_sdk::notes::{split_heat, OutputRules};
use fuego_sdk::scanner::WalletKeys;
use fuego_sdk::transaction_builder::{
    build_place_order_transaction, BuiltTransaction, DecoyEntry, SpendableOutput,
    MINIMUM_FEE,
};
use rand::{rngs::ThreadRng, RngCore};

use super::{WalletService, XfgNeed, XfgSelection, RING_MIXIN};
use crate::daemon::LimitOrder;

const COIN: u64 = 10_000_000;
/// CryptoNoteConfig.h ORDER_PRICE_TICK.
const ORDER_PRICE_TICK: u64 = COIN / 100_000;
/// CryptoNoteConfig.h LIMIT_ORDER_MIN_XFG.
const LIMIT_ORDER_MIN_XFG: u64 = COIN;
/// CryptoNoteConfig.h LIMIT_ORDER_DEFAULT_TTL_BLOCKS / MAX_TTL_BLOCKS.
const DEFAULT_TTL_BLOCKS: u64 = 1260;
const MAX_TTL_BLOCKS: u64 = 5400;
/// OrderbookAuction.h POOL_ORDER_ID_PREFIX: reserved for the pool's orders.
const POOL_ORDER_ID_PREFIX: u8 = 0xF0;
const SELL_XFG: u8 = 1;

/// A HEAT-per-XFG price string as chain atomics, using integers only.
pub fn parse_order_price(text: &str) -> Result<u64, String> {
    let invalid = || format!("invalid price: {text:?}");
    let (whole, fraction) = text.split_once('.').unwrap_or((text, ""));
    let digits = |part: &str| part.bytes().all(|b| b.is_ascii_digit());
    if whole.is_empty() && fraction.is_empty() || !digits(whole) || !digits(fraction) {
        return Err(invalid());
    }
    if fraction.len() > 7 {
        return Err("price has more than 7 decimals".into());
    }
    let whole: u64 = if whole.is_empty() { 0 } else { whole.parse().map_err(|_| invalid())? };
    let fraction: u64 = format!("{fraction:0<7}").parse().map_err(|_| invalid())?;
    let atomic = whole
        .checked_mul(COIN)
        .and_then(|w| w.checked_add(fraction))
        .ok_or_else(invalid)?;
    if atomic == 0 || atomic % ORDER_PRICE_TICK != 0 {
        return Err("price must be a positive multiple of 0.00001".into());
    }
    Ok(atomic)
}

fn order_expiry(next_height: u64, ttl_blocks: u64) -> Result<u32, String> {
    let ttl = if ttl_blocks == 0 { DEFAULT_TTL_BLOCKS } else { ttl_blocks };
    if ttl > MAX_TTL_BLOCKS {
        return Err(format!("ttlBlocks {ttl} exceeds {MAX_TTL_BLOCKS}"));
    }
    u32::try_from(next_height + ttl).map_err(|_| "expiry height out of range".into())
}

fn new_order_id() -> [u8; 32] {
    let mut id = [0u8; 32];
    while id == [0u8; 32] || id[0] == POOL_ORDER_ID_PREFIX {
        rand::thread_rng().fill_bytes(&mut id);
    }
    id
}

pub(super) struct FeeInputs {
    pub(super) inputs: Vec<SpendableOutput>,
    pub(super) decoys: Vec<Vec<DecoyEntry>>,
    pub(super) key_images: Vec<[u8; 32]>,
}

impl WalletService {
    pub(super) async fn xfg_inputs(&self, need: &XfgNeed) -> Result<FeeInputs, String> {
        let XfgSelection { selected, decoys } = self.select_xfg(need, RING_MIXIN, OutputRules::Notes).await?;
        Ok(FeeInputs {
            decoys,
            key_images: selected.iter().map(|u| u.key_image).collect(),
            inputs: selected.iter().map(|u| u.into()).collect(),
        })
    }

    /// Escrows XFG in a sell order. Returns (tx hash, order id), both hex.
    pub async fn place_limit_order(
        &self,
        side: u8,
        amount: u64,
        target_price: u64,
        ttl_blocks: u64,
    ) -> Result<(String, String), String> {
        if side != SELL_XFG {
            return Err("BUY limit orders are not implemented: HEAT commitment inputs required".into());
        }
        if amount < LIMIT_ORDER_MIN_XFG {
            return Err("a sell order needs at least 1 XFG".into());
        }
        if target_price == 0 || target_price % ORDER_PRICE_TICK != 0 {
            return Err("price must be a positive multiple of 0.00001".into());
        }
        let expiry = order_expiry(self.daemon.next_block_height().await?, ttl_blocks)?;
        let escrow_output = 1;
        let funding = self.xfg_inputs(&XfgNeed::hearth(amount, escrow_output)).await?;

        let keys = self.wallet.lock().unwrap().wallet_keys();
        let order_id = new_order_id();
        let order_keys = derive_limit_order_keys(&keys.spend_secret, &order_id);
        let pool_seed = fuego_crypto::ring::cn_fast_hash(b"fuego.hearth.pool.commit.key.v1");
        let pool_key = fuego_crypto::ring::secret_key_to_public_key(
            &fuego_crypto::ring::hash_to_scalar(&pool_seed),
        );
        let built = build_place_order_transaction(
            &funding.inputs,
            &funding.decoys,
            side,
            amount,
            target_price,
            expiry,
            &order_id,
            &order_keys.address_hash,
            &pool_key,
            (&keys.spend_public, &keys.view_public),
            &keys.view_secret,
            MINIMUM_FEE,
            &mut rand::thread_rng(),
        )
        .map_err(|e| format!("build: {e}"))?;

        self.sync_engine().record_order_deposit(&OrderDeposit {
            order_id,
            address_hash: order_keys.address_hash,
            side,
            amount,
            target_price,
        })?;
        let tx_hash = self.broadcast_built(built, funding.key_images).await?;
        Ok((tx_hash, hex::encode(order_id)))
    }

    /// Orders on chain whose keys this wallet derives.
    pub async fn my_limit_orders(&self) -> Result<Vec<LimitOrder>, String> {
        let spend_secret = self.wallet.lock().unwrap().wallet_keys().spend_secret;
        Ok(self
            .daemon
            .get_limit_orders()
            .await?
            .into_iter()
            .filter(|o| is_own_limit_order(&spend_secret, &o.order_id, &o.address_hash))
            .collect())
    }

    async fn my_limit_order(&self, order_id: &str) -> Result<LimitOrder, String> {
        let wanted: [u8; 32] = hex::decode(order_id)
            .ok()
            .and_then(|b| b.try_into().ok())
            .ok_or("invalid order_id")?;
        self.my_limit_orders()
            .await?
            .into_iter()
            .find(|o| o.order_id == wanted)
            .ok_or_else(|| "no such order belongs to this wallet".into())
    }

    async fn spend_order(
        &self,
        order: &LimitOrder,
        heat_payout: u64,
        build: impl FnOnce(&OrderSpend, &mut ThreadRng) -> fuego_sdk::Result<BuiltTransaction>,
    ) -> Result<String, String> {
        let largest_heat_note = self.largest_open_heat_note().await?;
        let (heat_notes, _dust) = split_heat(heat_payout, largest_heat_note).map_err(|e| e.to_string())?;
        let funding = self.xfg_inputs(&XfgNeed::hearth(0, heat_notes.len())).await?;
        let keys: WalletKeys = self.wallet.lock().unwrap().wallet_keys();
        let built = build(
            &OrderSpend {
                order_id: &order.order_id,
                wallet_spend_secret: &keys.spend_secret,
                wallet_spend_public: &keys.spend_public,
                wallet_view_public: &keys.view_public,
                wallet_view_secret: &keys.view_secret,
                fee_inputs: &funding.inputs,
                fee_decoys: &funding.decoys,
                fee: MINIMUM_FEE,
                largest_heat_note,
            },
            &mut rand::thread_rng(),
        )
        .map_err(|e| format!("build: {e}"))?;
        self.broadcast_built(built, funding.key_images).await
    }

    pub async fn cancel_limit_order(&self, order_id: &str) -> Result<String, String> {
        let order = self.my_limit_order(order_id).await?;
        if !order.resting {
            return Err("order is no longer filling; withdraw it instead".into());
        }
        self.spend_order(&order, 0, |spend, rng| spend.cancel(rng)).await
    }

    /// Refuses a node's figures that would leave escrow behind for the miner.
    fn ensure_escrow_is_whole(&self, order: &LimitOrder) -> Result<(), String> {
        let deposit = self.sync_engine().order_deposit(&order.order_id).ok_or(
            "this wallet has not seen the order's deposit yet; let it finish syncing",
        )?;
        let proceeds = if deposit.side == SELL_XFG { order.proceeds_heat } else { order.proceeds_xfg };
        if order.side != deposit.side || !deposit.accounts_for(order.amount, proceeds) {
            return Err("the node reports less escrow than this order's proceeds account for; \
                        not withdrawing"
                .into());
        }
        Ok(())
    }

    /// Takes the unfilled escrow and every fill's proceeds.
    pub async fn withdraw_limit_order(&self, order_id: &str) -> Result<String, String> {
        let order = self.my_limit_order(order_id).await?;
        let (xfg, heat) = if order.side == SELL_XFG {
            (order.amount, order.proceeds_heat)
        } else {
            (order.proceeds_xfg, order.amount)
        };
        if xfg == 0 && heat == 0 {
            return Err("nothing to withdraw".into());
        }
        self.ensure_escrow_is_whole(&order)?;
        self.spend_order(&order, heat, |spend, rng| spend.withdraw(xfg, heat, rng)).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mock_fuegod::MockFuegod;
    use fuego_sdk::serialization::add_limit_deposit_extra;
    use serde_json::json;

    #[test]
    fn prices_are_parsed_as_integers_in_tick_steps() {
        assert_eq!(parse_order_price("0.125").unwrap(), 1_250_000);
        assert_eq!(parse_order_price("8").unwrap(), 80_000_000);
        assert_eq!(parse_order_price(".00001").unwrap(), 100);
        assert_eq!(parse_order_price("922337203685.4775").unwrap(), 9_223_372_036_854_775_000);
        for bad in ["", ".", "0", "0.000001", "0.00000001", "1e3", "-1", "+1", "1,5", " 1", "NaN",
                    "99999999999999999999"] {
            assert!(parse_order_price(bad).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn expiry_counts_from_the_next_block() {
        assert_eq!(order_expiry(1_000, 0).unwrap(), 2_260);
        assert_eq!(order_expiry(1_000, 5_400).unwrap(), 6_400);
        assert!(order_expiry(1_000, 5_401).is_err());
    }

    fn order_replies(order_id: [u8; 32], address_hash: [u8; 32]) -> impl Fn(&str, &serde_json::Value) -> Option<serde_json::Value> {
        let order = move |id: [u8; 32], hash: [u8; 32]| json!({
            "order_id": hex::encode(id), "address_hash": hex::encode(hash), "side": 1,
            "amount": 5 * COIN, "proceeds_xfg": 0, "proceeds_heat": 7, "target_price": 100,
            "expiration": 9, "withdrawn": false
        });
        move |target, _| {
            (target == "/get_limit_orders").then(|| json!({
                "status": "OK",
                "orders": [order(order_id, address_hash), order([3; 32], [4; 32])]
            }))
        }
    }

    #[tokio::test]
    async fn only_orders_this_wallet_derived_are_its_own() {
        let dir = tempfile::tempdir().unwrap();
        let probe = WalletService::new([7u8; 32], "http://127.0.0.1:1", dir.path().to_path_buf(), false).unwrap();
        let spend_secret = probe.wallet.lock().unwrap().wallet_keys().spend_secret;
        drop(probe);
        let order_id = [9u8; 32];
        let hash = derive_limit_order_keys(&spend_secret, &order_id).address_hash;
        let fuegod = MockFuegod::start(order_replies(order_id, hash)).await;
        let wallet = WalletService::new([7u8; 32], &fuegod.url, dir.path().to_path_buf(), false).unwrap();

        let mine = wallet.my_limit_orders().await.unwrap();
        assert_eq!(mine.len(), 1);
        assert_eq!((mine[0].order_id, mine[0].proceeds_heat, mine[0].resting), (order_id, 7, true));
        let foreign = wallet.withdraw_limit_order(&hex::encode([3u8; 32])).await.unwrap_err();
        assert_eq!(foreign, "no such order belongs to this wallet");
    }

    #[tokio::test]
    async fn a_withdraw_never_leaves_unaccounted_escrow_to_the_miner() {
        let dir = tempfile::tempdir().unwrap();
        let spend_secret = {
            let probe = WalletService::new([7u8; 32], "http://127.0.0.1:1", dir.path().to_path_buf(), false).unwrap();
            let secret = probe.wallet.lock().unwrap().wallet_keys().spend_secret;
            secret
        };
        let order_id = [9u8; 32];
        let address_hash = derive_limit_order_keys(&spend_secret, &order_id).address_hash;
        let fuegod = MockFuegod::start(order_replies(order_id, address_hash)).await;
        let wallet = WalletService::new([7u8; 32], &fuegod.url, dir.path().to_path_buf(), false).unwrap();
        let order_hex = hex::encode(order_id);
        let withdraw = || wallet.withdraw_limit_order(&order_hex);

        assert!(withdraw().await.unwrap_err().contains("has not seen"));

        // The node reports 5 XFG left of 500 and 7 atoms of HEAT for the rest.
        let signed = OrderDeposit { order_id, address_hash, side: SELL_XFG, amount: 500 * COIN, target_price: 1_000_000 };
        wallet.sync_engine().record_order_deposit(&signed).unwrap();
        let forged = OrderDeposit { amount: 5 * COIN, ..signed };
        wallet.sync_engine().record_order_deposit(&forged).unwrap();
        assert!(withdraw().await.unwrap_err().contains("less escrow"));
    }

    /// Consensus settles by the side it stored, not the side a node reports.
    #[tokio::test]
    async fn a_withdraw_refuses_a_side_the_deposit_did_not_sign() {
        let dir = tempfile::tempdir().unwrap();
        let order_id = [9u8; 32];
        let spend_secret = {
            let probe = WalletService::new([7u8; 32], "http://127.0.0.1:1", dir.path().to_path_buf(), false).unwrap();
            let secret = probe.wallet.lock().unwrap().wallet_keys().spend_secret;
            secret
        };
        let address_hash = derive_limit_order_keys(&spend_secret, &order_id).address_hash;
        let fuegod = MockFuegod::start(order_replies(order_id, address_hash)).await;
        let wallet = WalletService::new([7u8; 32], &fuegod.url, dir.path().to_path_buf(), false).unwrap();
        let buy = OrderDeposit { order_id, address_hash, side: 0, amount: 5 * COIN, target_price: 1_000_000 };
        wallet.sync_engine().record_order_deposit(&buy).unwrap();

        let refusal = wallet.withdraw_limit_order(&hex::encode(order_id)).await.unwrap_err();
        assert!(refusal.contains("less escrow"), "{refusal}");
    }

    #[tokio::test]
    async fn the_scan_records_only_this_wallets_deposits() {
        let dir = tempfile::tempdir().unwrap();
        let wallet = WalletService::new([7u8; 32], "http://127.0.0.1:1", dir.path().to_path_buf(), false).unwrap();
        let spend_secret = wallet.wallet.lock().unwrap().wallet_keys().spend_secret;
        let engine = wallet.sync_engine();
        let extra_for = |order_id: [u8; 32], address_hash: [u8; 32]| {
            let mut extra = vec![1u8];
            extra.extend_from_slice(&[2u8; 32]);
            add_limit_deposit_extra(&mut extra, SELL_XFG, 3 * COIN, 1_000_000, 9_000, &order_id, &address_hash);
            extra
        };
        let mine = derive_limit_order_keys(&spend_secret, &[9; 32]).address_hash;
        engine.remember_own_order_deposit(&extra_for([9; 32], mine)).unwrap();
        engine.remember_own_order_deposit(&extra_for([3; 32], [4; 32])).unwrap();

        let recorded = engine.order_deposit(&[9; 32]).unwrap();
        assert_eq!((recorded.side, recorded.amount, recorded.target_price), (SELL_XFG, 3 * COIN, 1_000_000));
        assert_eq!(engine.order_deposit(&[3; 32]), None);
    }

    #[tokio::test]
    async fn placement_refuses_buy_and_dust() {
        let dir = tempfile::tempdir().unwrap();
        let wallet = WalletService::new([7u8; 32], "http://127.0.0.1:1", dir.path().to_path_buf(), false).unwrap();
        assert!(wallet.place_limit_order(0, 2 * COIN, 100, 0).await.unwrap_err().contains("BUY"));
        assert!(wallet.place_limit_order(1, COIN - 1, 100, 0).await.unwrap_err().contains("at least 1 XFG"));
        assert!(wallet.place_limit_order(1, COIN, 101, 0).await.unwrap_err().contains("multiple"));
    }
}
