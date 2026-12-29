//! Chain reorganisations. The scan state is saved every few blocks. When the node
//! no longer knows the last scanned block, the wallet returns to the newest saved
//! state whose block it does know and scans on from there.

use fuego_sdk::scanner::ScannerStateSnapshot;
use serde::{Deserialize, Serialize};

use super::{PendingTx, SyncEngine};

const CHECKPOINTS_TREE: &str = "checkpoints";
const MINED_SENDS_TREE: &str = "mined_sends";
const CHECKPOINT_INTERVAL: u64 = 50;
const MAX_CHECKPOINTS: usize = 4;

#[derive(Serialize, Deserialize)]
struct Checkpoint {
    block_id: [u8; 32],
    state: ScannerStateSnapshot,
}

impl SyncEngine {
    /// The last scanned block, then the checkpoints, newest first.
    pub(super) fn known_blocks(&self) -> Vec<[u8; 32]> {
        if self.wallet.lock().unwrap().height() == 0 {
            return Vec::new();
        }
        let mut blocks: Vec<[u8; 32]> = self.top_hash().into_iter().collect();
        blocks.extend(self.checkpoints().into_iter().map(|c| c.block_id));
        blocks.dedup();
        blocks
    }

    fn checkpoints(&self) -> Vec<Checkpoint> {
        let Ok(tree) = self.db.open_tree(CHECKPOINTS_TREE) else { return Vec::new() };
        tree.iter()
            .rev()
            .filter_map(|entry| bincode::deserialize(&entry.ok()?.1).ok())
            .collect()
    }

    pub(super) fn save_checkpoint(&self) -> Result<(), String> {
        let failed = |e: String| format!("cannot save a checkpoint: {e}");
        let Some(block_id) = self.top_hash() else { return Ok(()) };
        let state = self.wallet.lock().unwrap().snapshot_state();
        let height = state.height;
        let existing: Vec<u64> = self.checkpoints().iter().map(|c| c.state.height).collect();
        if existing.first().is_some_and(|newest| height < newest + CHECKPOINT_INTERVAL) {
            return Ok(());
        }
        let bytes = bincode::serialize(&Checkpoint { block_id, state })
            .map_err(|e| failed(e.to_string()))?;
        let tree = self.db.open_tree(CHECKPOINTS_TREE).map_err(|e| failed(e.to_string()))?;
        tree.insert(height.to_be_bytes(), bytes).map_err(|e| failed(e.to_string()))?;
        for expired in existing.iter().skip(MAX_CHECKPOINTS - 1) {
            tree.remove(expired.to_be_bytes()).map_err(|e| failed(e.to_string()))?;
        }
        let kept = existing.len().min(MAX_CHECKPOINTS - 1);
        let oldest = kept.checked_sub(1).map_or(height, |last| existing[last]);
        self.forget_mined_sends(oldest)
    }

    pub(super) fn clear_checkpoints(&self) {
        let cleared = self.db.open_tree(CHECKPOINTS_TREE).and_then(|tree| tree.clear());
        if let Err(e) = cleared {
            log::error!("cannot clear the checkpoints: {e}");
        }
    }

    /// Returns to the checkpoint at `block_id`, or to an empty wallet if there is
    /// none. Sends mined above it are pending again.
    pub(super) fn roll_back_to(&self, block_id: &[u8; 32]) -> Result<(), String> {
        let checkpoint = self.checkpoints().into_iter().find(|c| c.block_id == *block_id);
        let height = checkpoint.as_ref().map_or(0, |c| c.state.height);

        let mut pending = self.pending();
        pending.extend(self.sends_mined_above(height)?);
        self.store_pending(&pending);
        {
            let wallet = self.wallet.lock().unwrap();
            log::warn!("blocks {} to {} were replaced, scanning them again", height + 1, wallet.height());
            match &checkpoint {
                Some(checkpoint) => wallet.restore_state(&checkpoint.state),
                None => wallet.reset_scan_state(),
            }
            let images: Vec<[u8; 32]> = pending.iter().flat_map(|p| p.key_images.clone()).collect();
            wallet.reserve_pending(&images);
            *self.top.lock().unwrap() = checkpoint.map(|c| c.block_id);
            if height == 0 {
                let _ = self.db.remove(super::KEY_TOP_HASH);
            }
        }
        self.persist_state();

        let failed = |e: sled::Error| format!("cannot roll back: {e}");
        let tree = self.db.open_tree(CHECKPOINTS_TREE).map_err(failed)?;
        for key in tree.range((height + 1).to_be_bytes()..).keys() {
            tree.remove(key.map_err(failed)?).map_err(failed)?;
        }
        Ok(())
    }

    /// Kept until the oldest checkpoint is past `height`: a reorganisation can
    /// put the transaction back into the mempool.
    pub(super) fn remember_mined_send(&self, sent: &PendingTx, height: u64) -> Result<(), String> {
        let failed = |e: String| format!("cannot record a mined send: {e}");
        let bytes = bincode::serialize(&(height, sent)).map_err(|e| failed(e.to_string()))?;
        let tree = self.db.open_tree(MINED_SENDS_TREE).map_err(|e| failed(e.to_string()))?;
        tree.insert(sent.tx_hash, bytes).map_err(|e| failed(e.to_string()))?;
        Ok(())
    }

    fn mined_sends(&self) -> Result<Vec<(u64, PendingTx)>, String> {
        let failed = |e: String| format!("cannot read the mined sends: {e}");
        let tree = self.db.open_tree(MINED_SENDS_TREE).map_err(|e| failed(e.to_string()))?;
        tree.iter()
            .values()
            .map(|bytes| {
                bincode::deserialize(&bytes.map_err(|e| failed(e.to_string()))?)
                    .map_err(|e| failed(e.to_string()))
            })
            .collect()
    }

    fn sends_mined_above(&self, height: u64) -> Result<Vec<PendingTx>, String> {
        let pending = self.pending();
        Ok(self
            .mined_sends()?
            .into_iter()
            .filter(|(mined_at, sent)| {
                *mined_at > height && !pending.iter().any(|p| p.tx_hash == sent.tx_hash)
            })
            .map(|(_, sent)| sent)
            .collect())
    }

    fn forget_mined_sends(&self, height: u64) -> Result<(), String> {
        let failed = |e: sled::Error| format!("cannot forget a mined send: {e}");
        let tree = self.db.open_tree(MINED_SENDS_TREE).map_err(failed)?;
        for (mined_at, sent) in self.mined_sends()? {
            if mined_at <= height {
                tree.remove(sent.tx_hash).map_err(failed)?;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::super::hearth_tests::{block_paying, chain_reply, payment_to, service};
    use super::*;
    use crate::mock_fuegod::MockFuegod;
    use crate::wallet_service::{WalletService, COIN};
    use std::sync::{Arc, Mutex};

    type Block = ([u8; 32], Vec<u8>);
    type Chain = Arc<Mutex<Vec<Block>>>;

    /// Genesis has the id [0; 32]; block n of a branch has the id [branch, n, 0, ...].
    fn block(branch: u8, height: usize, content: &[u8]) -> Block {
        let mut id = [0u8; 32];
        (id[0], id[1]) = (branch, height as u8);
        (id, content.to_vec())
    }

    fn payment(amounts: &[u64]) -> Vec<u8> {
        let dir = tempfile::tempdir().unwrap();
        let (outputs, extra) = payment_to(&service("http://127.0.0.1:1", &dir), amounts);
        block_paying(outputs, extra, 1)
    }

    /// Answers like fuegod: from the first block of the request that is on the
    /// chain, at most 60 blocks.
    async fn node(chain: &Chain) -> MockFuegod {
        let chain = chain.clone();
        MockFuegod::start(move |target, body| {
            let chain = chain.lock().unwrap();
            let start = body
                .as_str()
                .and_then(|raw| hex::decode(raw).ok())
                .and_then(|raw| {
                    let position = |id: &[u8; 32]| raw.windows(32).position(|w| w == id);
                    let named = chain.iter().enumerate().skip(1).rev();
                    named
                        .filter_map(|(height, (id, _))| Some((position(id)?, height)))
                        .min()
                        .map(|(_, height)| height)
                })
                .unwrap_or(0);
            let end = chain.len().min(start + 60);
            chain_reply(target, body, start as u64, &chain[start..end], chain.len() as u64)
        })
        .await
    }

    async fn sync(wallet: &WalletService) {
        while wallet.sync_once().await.unwrap() > 0 {}
    }

    fn branch(chain: &Chain, from: usize, branch_id: u8, contents: Vec<Vec<u8>>) {
        let mut chain = chain.lock().unwrap();
        chain.truncate(from);
        for content in contents {
            let height = chain.len();
            chain.push(block(branch_id, height, &content));
        }
    }

    #[tokio::test]
    async fn an_orphaned_block_takes_its_coins_with_it() {
        let empty = Vec::<u8>::new;
        let kept = payment(&[2 * COIN, 3 * COIN]);
        let orphaned = payment(&[20 * COIN, 30 * COIN]);
        let replacement = payment(&[COIN, 4 * COIN]);
        let chain = Chain::default();
        let mut contents: Vec<Vec<u8>> = (0..120).map(|_| empty()).collect();
        contents[3] = kept;
        contents[119] = orphaned;
        branch(&chain, 0, 0, contents);
        chain.lock().unwrap()[0].0 = [0; 32];

        let fuegod = node(&chain).await;
        let dir = tempfile::tempdir().unwrap();
        let wallet = service(&fuegod.url, &dir);
        sync(&wallet).await;
        assert_eq!(wallet.balance_full().await.confirmed, 55 * COIN);

        let mined = PendingTx {
            tx_hash: [9; 32],
            key_images: vec![[8; 32]],
            serialized_hex: String::new(),
            created_height: 0,
        };
        let engine = wallet.sync_engine();
        engine.remember_mined_send(&mined, 119).unwrap();

        branch(&chain, 119, 1, vec![replacement, empty()]);
        sync(&wallet).await;

        assert_eq!(wallet.balance_full().await.confirmed, 10 * COIN);
        assert_eq!(wallet.wallet.lock().unwrap().height(), 120);
        let pending: Vec<[u8; 32]> = engine.pending().iter().map(|p| p.tx_hash).collect();
        assert_eq!(pending, [[9; 32]], "its transaction is unmined again");
        let asked = fuegod.requests().iter().filter(|r| r.target == "/queryblockslite.bin").count();
        assert!(asked <= 6, "it must not start again from genesis: {asked} requests");
    }

    #[tokio::test]
    async fn a_wallet_without_a_shared_checkpoint_starts_over() {
        let chain = Chain::default();
        branch(&chain, 0, 0, vec![vec![], payment(&[20 * COIN, 30 * COIN])]);
        let fuegod = node(&chain).await;
        let dir = tempfile::tempdir().unwrap();
        let wallet = service(&fuegod.url, &dir);
        sync(&wallet).await;
        assert_eq!(wallet.balance_full().await.confirmed, 50 * COIN);

        branch(&chain, 1, 1, vec![payment(&[COIN, 4 * COIN]), vec![]]);
        sync(&wallet).await;
        assert_eq!(wallet.balance_full().await.confirmed, 5 * COIN);
    }
}
