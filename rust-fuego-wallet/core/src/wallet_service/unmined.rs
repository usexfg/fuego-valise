//! Transactions a node accepted that no block has taken. Their inputs stay
//! reserved. fuego-suite forgets a mempool transaction after 12 hours, and only
//! then, when the user asks, are the inputs freed. That does not cancel the
//! transaction: a node that kept it can still have it mined.

use super::{SyncEngine, WalletService};

/// CryptoNoteConfig.h CRYPTONOTE_MEMPOOL_TX_LIVETIME.
const MEMPOOL_LIFETIME_SECS: u64 = 12 * 60 * 60;
/// When each pending transaction was sent, by transaction hash.
const PENDING_SINCE_TREE: &str = "pending_since";

#[derive(Debug, PartialEq)]
pub struct UnminedTransaction {
    pub tx_hash: [u8; 32],
    pub releasable_in_secs: u64,
}

pub(super) fn unix_now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_secs())
}

impl SyncEngine {
    /// The recorded send time, recording `now` for a transaction that has none.
    pub(super) fn pending_since(&self, tx_hash: &[u8; 32], now: u64) -> Result<u64, String> {
        let failed = |e: String| format!("cannot record when the transaction was sent: {e}");
        let tree = self.db.open_tree(PENDING_SINCE_TREE).map_err(|e| failed(e.to_string()))?;
        if let Some(bytes) = tree.get(tx_hash).map_err(|e| failed(e.to_string()))? {
            return bincode::deserialize(&bytes).map_err(|e| failed(e.to_string()));
        }
        let bytes = bincode::serialize(&now).map_err(|e| failed(e.to_string()))?;
        tree.insert(tx_hash, bytes).map_err(|e| failed(e.to_string()))?;
        tree.flush().map_err(|e| failed(e.to_string()))?;
        Ok(now)
    }

    fn releasable_in(&self, tx_hash: &[u8; 32]) -> Result<u64, String> {
        let now = unix_now();
        let age = now.saturating_sub(self.pending_since(tx_hash, now)?);
        Ok(MEMPOOL_LIFETIME_SECS.saturating_sub(age))
    }
}

impl WalletService {
    pub fn unmined_transactions(&self) -> Result<Vec<UnminedTransaction>, String> {
        let engine = self.sync_engine();
        engine
            .pending()
            .iter()
            .map(|p| {
                Ok(UnminedTransaction {
                    tx_hash: p.tx_hash,
                    releasable_in_secs: engine.releasable_in(&p.tx_hash)?,
                })
            })
            .collect()
    }

    /// Frees the inputs of a transaction the network has had time to forget.
    /// Refuses while the wallet lags the node, because it may already be mined.
    pub async fn release_transaction(&self, tx_hash_hex: &str) -> Result<(), String> {
        let wanted: [u8; 32] = hex::decode(tx_hash_hex)
            .ok()
            .and_then(|b| b.try_into().ok())
            .ok_or("invalid transaction hash")?;
        let engine = self.sync_engine();
        let pending = engine
            .pending()
            .into_iter()
            .find(|p| p.tx_hash == wanted)
            .ok_or("no such unmined transaction")?;
        let wait = engine.releasable_in(&wanted)?;
        if wait > 0 {
            return Err(format!("a node may still mine it; it can be released in {wait} seconds"));
        }
        let node_height = self.daemon.next_block_height().await?;
        if self.wallet.lock().unwrap().height().saturating_add(1) < node_height {
            return Err("wallet is still syncing; try again once it has caught up".into());
        }
        for key_image in &pending.key_images {
            if self.daemon.is_key_image_spent(key_image).await? {
                return Err("its inputs are already spent on chain; wait for the wallet to sync".into());
            }
        }
        self.abandon_pending(wanted, &pending.key_images);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mock_fuegod::MockFuegod;
    use crate::wallet_service::PendingTx;
    use serde_json::json;

    const HASH: [u8; 32] = [5; 32];
    const IMAGE: [u8; 32] = [6; 32];
    const NODE_HEIGHT: u64 = 100;

    fn node(spent: bool) -> impl Fn(&str, &serde_json::Value) -> Option<serde_json::Value> {
        move |target, _| match target {
            "/getheight" => Some(json!({ "status": "OK", "height": NODE_HEIGHT })),
            "/is_key_image_spent" => Some(json!({ "status": "OK", "spent": spent })),
            _ => None,
        }
    }

    fn with_pending(url: &str, dir: &tempfile::TempDir, sent_secs_ago: u64) -> WalletService {
        let wallet =
            WalletService::new([7u8; 32], url, dir.path().to_path_buf(), false).unwrap();
        let engine = wallet.sync_engine();
        engine.store_pending(&[PendingTx {
            tx_hash: HASH,
            key_images: vec![IMAGE],
            serialized_hex: String::new(),
            created_height: 0,
        }]);
        engine.pending_since(&HASH, unix_now() - sent_secs_ago).unwrap();
        wallet.wallet.lock().unwrap().reserve_pending(&[IMAGE]);
        wallet.wallet.lock().unwrap().set_height(NODE_HEIGHT - 1);
        wallet
    }

    async fn refusal(wallet: &WalletService) -> String {
        let refused = wallet.release_transaction(&hex::encode(HASH)).await.unwrap_err();
        assert_eq!(wallet.sync_engine().pending().len(), 1, "{refused}");
        refused
    }

    #[tokio::test]
    async fn an_old_unmined_transaction_is_released_once() {
        let fuegod = MockFuegod::start(node(false)).await;
        let dir = tempfile::tempdir().unwrap();
        let wallet = with_pending(&fuegod.url, &dir, MEMPOOL_LIFETIME_SECS);

        assert_eq!(wallet.unmined_transactions().unwrap()[0].releasable_in_secs, 0);
        wallet.release_transaction(&hex::encode(HASH)).await.unwrap();

        assert_eq!(wallet.unmined_transactions().unwrap(), vec![]);
        let again = wallet.release_transaction(&hex::encode(HASH)).await.unwrap_err();
        assert_eq!(again, "no such unmined transaction");
        let asked = fuegod.requests();
        let spent_check = asked.iter().find(|r| r.target == "/is_key_image_spent").unwrap();
        assert_eq!(spent_check.body["key_image"], hex::encode(IMAGE));
    }

    #[tokio::test]
    async fn release_waits_for_the_mempool_to_forget() {
        let fuegod = MockFuegod::start(node(false)).await;
        let dir = tempfile::tempdir().unwrap();
        let wallet = with_pending(&fuegod.url, &dir, MEMPOOL_LIFETIME_SECS - 60);

        assert!(refusal(&wallet).await.contains("can be released in"));
    }

    #[tokio::test]
    async fn release_refuses_spent_inputs_a_lagging_wallet_and_a_silent_node() {
        let dir = tempfile::tempdir().unwrap();
        let spent = MockFuegod::start(node(true)).await;
        let wallet = with_pending(&spent.url, &dir, MEMPOOL_LIFETIME_SECS);
        assert!(refusal(&wallet).await.contains("already spent"));

        wallet.wallet.lock().unwrap().set_height(NODE_HEIGHT - 2);
        assert!(refusal(&wallet).await.contains("still syncing"));
        drop(wallet);

        let silent = MockFuegod::start(|target, _| {
            (target == "/getheight").then(|| json!({ "status": "OK", "height": NODE_HEIGHT }))
        })
        .await;
        let wallet = with_pending(&silent.url, &dir, MEMPOOL_LIFETIME_SECS);
        assert!(refusal(&wallet).await.contains("/is_key_image_spent"));
    }

    #[tokio::test]
    async fn a_transaction_with_no_send_time_starts_its_wait_when_first_seen() {
        let dir = tempfile::tempdir().unwrap();
        let wallet =
            WalletService::new([7u8; 32], "http://127.0.0.1:1", dir.path().to_path_buf(), false)
                .unwrap();
        wallet.sync_engine().store_pending(&[PendingTx {
            tx_hash: HASH,
            key_images: vec![IMAGE],
            serialized_hex: String::new(),
            created_height: 0,
        }]);

        let listed = wallet.unmined_transactions().unwrap();
        assert!(listed[0].releasable_in_secs > MEMPOOL_LIFETIME_SECS - 5);
    }
}
