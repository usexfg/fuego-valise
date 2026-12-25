//! Hearth limit orders: per-order keys, ownership proofs and the cancel and
//! withdraw transactions, byte for byte as fuego-suite's `TransactionExtra.cpp`.

use fuego_crypto::ring::{
    cn_fast_hash, generate_signature, hash_to_scalar, secret_key_to_public_key,
};
use rand::{CryptoRng, RngCore};
use zeroize::{Zeroize, Zeroizing};

use crate::error::{Result, SdkError};
use crate::serialization::{serialize_prefix, TransactionPrefix, TxOutput, HEAT_TERM};
use crate::transaction_builder::{
    assemble_outputs_with_extra, decompose_change, decompose_heat_into_bills,
    key_inputs_with_signers, BuildCommitmentDestination, BuildDestination, BuiltTransaction,
    DecoyEntry, SpendableOutput, DEFAULT_DUST_THRESHOLD,
};

pub const TX_EXTRA_ORDER_CANCEL: u8 = 0x0F;
pub const TX_EXTRA_LIMIT_WITHDRAW: u8 = 0xFE;

pub struct LimitOrderKeys {
    pub spend_public: [u8; 32],
    pub spend_secret: [u8; 32],
    pub view_public: [u8; 32],
    /// What the chain stores for the order: H(spend_public || view_public).
    pub address_hash: [u8; 32],
}

impl Drop for LimitOrderKeys {
    fn drop(&mut self) {
        self.spend_secret.zeroize();
    }
}

fn hash_of(parts: &[&[u8]]) -> [u8; 32] {
    cn_fast_hash(&parts.concat())
}

fn order_scalar(domain: &str, wallet_spend_secret: &[u8; 32], order_id: &[u8; 32]) -> Zeroizing<[u8; 32]> {
    let preimage = Zeroizing::new([domain.as_bytes(), wallet_spend_secret, order_id].concat());
    Zeroizing::new(hash_to_scalar(&preimage))
}

pub fn derive_limit_order_keys(wallet_spend_secret: &[u8; 32], order_id: &[u8; 32]) -> LimitOrderKeys {
    let spend_secret = order_scalar("FuegoLimitOrderSpendV1", wallet_spend_secret, order_id);
    let view_secret = order_scalar("FuegoLimitOrderViewV1", wallet_spend_secret, order_id);
    let spend_public = secret_key_to_public_key(&spend_secret);
    let view_public = secret_key_to_public_key(&view_secret);
    LimitOrderKeys {
        spend_public,
        spend_secret: *spend_secret,
        view_public,
        address_hash: hash_of(&[&spend_public, &view_public]),
    }
}

pub fn is_own_limit_order(
    wallet_spend_secret: &[u8; 32],
    order_id: &[u8; 32],
    address_hash: &[u8; 32],
) -> bool {
    derive_limit_order_keys(wallet_spend_secret, order_id).address_hash == *address_hash
}

pub fn limit_cancel_auth_hash(order_id: &[u8; 32], address_hash: &[u8; 32]) -> [u8; 32] {
    hash_of(&[b"FuegoLimitCancelV1", order_id, address_hash])
}

pub fn limit_withdraw_auth_hash(
    order_id: &[u8; 32],
    address_hash: &[u8; 32],
    outputs_hash: &[u8; 32],
) -> [u8; 32] {
    hash_of(&[b"FuegoLimitWithdrawV1", order_id, address_hash, outputs_hash])
}

/// The hash of a prefix holding nothing but the outputs.
pub fn limit_withdraw_outputs_hash(outputs: &[TxOutput]) -> [u8; 32] {
    cn_fast_hash(&serialize_prefix(&TransactionPrefix {
        version: 0,
        unlock_time: 0,
        inputs: Vec::new(),
        outputs: outputs.to_vec(),
        extra: Vec::new(),
    }))
}

fn sign_as_order(
    keys: &LimitOrderKeys,
    auth_hash: &[u8; 32],
    rng: &mut (impl RngCore + CryptoRng),
) -> Result<[u8; 64]> {
    generate_signature(auth_hash, &keys.spend_public, &keys.spend_secret, rng)
        .ok_or_else(|| SdkError::Crypto("limit order signature failed".into()))
}

pub fn limit_cancel_extra(order_id: &[u8; 32], keys: &LimitOrderKeys, proof: &[u8; 64]) -> Vec<u8> {
    [&[TX_EXTRA_ORDER_CANCEL][..], order_id, &keys.spend_public, &keys.view_public, proof].concat()
}

pub fn limit_withdraw_extra(
    order_id: &[u8; 32],
    keys: &LimitOrderKeys,
    outputs_hash: &[u8; 32],
    proof: &[u8; 64],
) -> Vec<u8> {
    [
        &[TX_EXTRA_LIMIT_WITHDRAW][..],
        order_id,
        &keys.spend_public,
        &keys.view_public,
        outputs_hash,
        proof,
    ]
    .concat()
}

/// The order a cancel or withdraw acts on, and the wallet acting on it.
pub struct OrderSpend<'a> {
    pub order_id: &'a [u8; 32],
    pub wallet_spend_secret: &'a [u8; 32],
    pub wallet_spend_public: &'a [u8; 32],
    pub wallet_view_public: &'a [u8; 32],
    pub wallet_view_secret: &'a [u8; 32],
    pub fee_inputs: &'a [SpendableOutput],
    pub fee_decoys: &'a [Vec<DecoyEntry>],
    pub fee: u64,
}

impl OrderSpend<'_> {
    fn fee_change(&self) -> Result<u64> {
        let found: u64 = self.fee_inputs.iter().map(|u| u.amount).sum();
        found
            .checked_sub(self.fee)
            .ok_or(SdkError::InsufficientFunds { need: self.fee, have: found })
    }

    fn pay_self(&self, amounts: &[u64]) -> Vec<BuildDestination> {
        amounts
            .iter()
            .flat_map(|amount| {
                let (chunks, dust) = decompose_change(*amount, DEFAULT_DUST_THRESHOLD);
                chunks.into_iter().chain((dust > 0).then_some(dust))
            })
            .map(|amount| BuildDestination {
                amount,
                spend_pub: *self.wallet_spend_public,
                view_pub: *self.wallet_view_public,
            })
            .collect()
    }

    /// Stops the order filling; escrow and proceeds wait for the withdraw.
    pub fn cancel(&self, rng: &mut (impl RngCore + CryptoRng)) -> Result<BuiltTransaction> {
        let keys = derive_limit_order_keys(self.wallet_spend_secret, self.order_id);
        let auth_hash = limit_cancel_auth_hash(self.order_id, &keys.address_hash);
        let extra = limit_cancel_extra(self.order_id, &keys, &sign_as_order(&keys, &auth_hash, rng)?);
        let (wire_inputs, signers) = key_inputs_with_signers(self.fee_inputs, self.fee_decoys)?;
        assemble_outputs_with_extra(
            &wire_inputs,
            &signers,
            &[],
            &self.pay_self(&[self.fee_change()?]),
            &[],
            self.wallet_view_secret,
            |_, _| Ok(extra),
            rng,
        )
    }

    /// Takes the remaining escrow and every fill's proceeds. `xfg` and `heat`
    /// must equal what the chain holds for the order.
    pub fn withdraw(
        &self,
        xfg: u64,
        heat: u64,
        rng: &mut (impl RngCore + CryptoRng),
    ) -> Result<BuiltTransaction> {
        let keys = derive_limit_order_keys(self.wallet_spend_secret, self.order_id);
        let (wire_inputs, signers) = key_inputs_with_signers(self.fee_inputs, self.fee_decoys)?;
        let heat_bills: Vec<BuildCommitmentDestination> = if heat == 0 {
            Vec::new()
        } else {
            decompose_heat_into_bills(heat)
                .into_iter()
                .map(|amount| BuildCommitmentDestination {
                    amount,
                    term: HEAT_TERM,
                    spend_pub: *self.wallet_spend_public,
                    view_pub: *self.wallet_view_public,
                })
                .collect()
        };
        assemble_outputs_with_extra(
            &wire_inputs,
            &signers,
            &heat_bills,
            &self.pay_self(&[self.fee_change()?, xfg]),
            &[],
            self.wallet_view_secret,
            |outputs, rng| {
                let outputs_hash = limit_withdraw_outputs_hash(outputs);
                let auth_hash =
                    limit_withdraw_auth_hash(self.order_id, &keys.address_hash, &outputs_hash);
                let proof = sign_as_order(&keys, &auth_hash, rng)?;
                Ok(limit_withdraw_extra(self.order_id, &keys, &outputs_hash, &proof))
            },
            rng,
        )
    }
}
