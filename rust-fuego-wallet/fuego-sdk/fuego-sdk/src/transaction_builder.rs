//! CryptoNote transaction construction, ported from
//! `src/WalletLegacy/WalletTransactionSender.cpp` +
//! `src/CryptoNoteCore/CryptoNoteFormatUtils.cpp` in the daemon:
//! bucket coin selection (`selectTransfersToSend`), decimal digit change
//! decomposition (`decompose_amount_into_digits`), deterministic tx secret
//! key (`generateDeterministicTransactionKeys`), decoy ring assembly
//! (`prepareKeyInputs`) and MLSAG signing.
//!
//! This module is pure (no I/O): the caller supplies spendable outputs,
//! decoys, destinations and an RNG.

use crate::error::{Result, SdkError};
use crate::serialization::{
    add_amm_swap_auth_extra, add_heat_dust_extra, add_heat_mint_auth_extra, add_limit_deposit_extra,
    add_lp_add_auth_extra, add_lp_remove_auth_extra, build_extra_with_pubkey, parse_extra_pubkey,
    serialize_inputs, serialize_tx, tx_prefix_hash, CommitmentOutputTarget, CommitmentSpendInput, KeyInput,
    OutputTarget, Transaction, TransactionPrefix, TxInput, TxOutput, HEAT_TERM,
};
use crate::notes::{exact_heat_notes, split_heat, OutputRules};
use fuego_crypto::ring::{
    check_ring_signature,
    derive_owner_bound_commit_key, derive_public_key, derive_secret_key, generate_key_derivation,
    generate_key_image, generate_ring_signature, secret_key_to_public_key, hash_to_scalar,
};
use fuego_crypto::ref10::{ge_p3_tobytes, ge_scalarmult_base, GeP3};
use rand::RngCore;
use std::collections::BTreeMap;

/// CryptoNoteConfig.h MINIMUM_FEE_8KH. From v11 a transaction with more than eight
/// outputs pays more: see [`OutputRules::minimum_fee`].
pub const MINIMUM_FEE: u64 = 8000;
/// Outputs below this are dust (CryptoNoteConfig.h DEFAULT_DUST_THRESHOLD).
pub const DEFAULT_DUST_THRESHOLD: u64 = 1000;
/// CryptoNoteConfig.h MAX_TX_MIXIN_SIZE.
pub const MAX_MIXIN: usize = 32;

/// A spendable output owned by this wallet.
#[derive(Debug, Clone)]
pub struct SpendableOutput {
    pub amount: u64,
    /// The one-time output key P.
    pub output_key: [u8; 32],
    /// The one-time secret key x such that x*G == P (receiver derivation).
    pub secret_key: [u8; 32],
    /// The key image I = x * H_p(P).
    pub key_image: [u8; 32],
    /// Global output index (from /get_o_indexes.bin).
    pub global_index: u32,
    /// Hash of the funding transaction.
    pub tx_hash: [u8; 32],
    /// Position of this output within its transaction (needed to attach
    /// global indices fetched per-tx).
    pub output_position: u32,
}

/// A decoy output entry from /getrandom_outs.bin.
#[derive(Debug, Clone)]
pub struct DecoyEntry {
    pub global_index: u32,
    pub out_key: [u8; 32],
}

/// One destination: an address and amount.
#[derive(Debug, Clone)]
pub struct BuildDestination {
    pub amount: u64,
    pub spend_pub: [u8; 32],
    pub view_pub: [u8; 32],
}

/// A commitment destination: HEAT, LP shares, a swap receipt or a term-locked
/// CD, owned by the address (`spend_pub`, `view_pub`).
///
/// The commit key is always owner-bound (`P = B + Hs(D,i)·G`).
#[derive(Debug, Clone)]
pub struct BuildCommitmentDestination {
    pub amount: u64,
    pub term: u32,
    pub spend_pub: [u8; 32],
    pub view_pub: [u8; 32],
}

/// Commit key for output `out_index`. Always owner-bound:
/// `P = B + Hs(D,i)·G`. Only the recipient spend key can authorize the output.
/// The legacy form is removed. No commitment outputs exist on-network.
fn commitment_key(
    derivation: &[u8; 32],
    out_index: usize,
    spend_pub: &[u8; 32],
) -> Result<[u8; 32]> {
    derive_owner_bound_commit_key(derivation, out_index as u64, spend_pub)
        .ok_or_else(|| SdkError::Crypto("owner-bound commitment key derivation failed".into()))
}

/// The secret transaction key of a transaction this wallet built, found by
/// matching the public key it carries. Transactions built before
/// [`ViewSecretKey`] existed were seeded with the view public key.
pub fn recover_tx_secret(
    prefix: &TransactionPrefix,
    view_secret: &ViewSecretKey,
) -> Option<([u8; 32], [u8; 32])> {
    let carried = parse_extra_pubkey(&prefix.extra)?;
    let view_public = secret_key_to_public_key(view_secret);
    [**view_secret, view_public]
        .iter()
        .map(|seed| tx_key_from_seed(seed, &prefix.inputs))
        .find(|(_, public)| *public == carried)
}

/// Outputs in ascending amount. The shuffle first puts equal amounts in random
/// order, so that a position never tells a payment from change.
fn shuffle_then_sort_by_amount<T>(outputs: &mut [T], amount: impl Fn(&T) -> u64, rng: &mut impl RngCore) {
    use rand::seq::SliceRandom;
    outputs.shuffle(rng);
    outputs.sort_by_key(amount);
}

/// The (spend, view) public keys outputs go to.
pub type OwnerKeys<'a> = (&'a [u8; 32], &'a [u8; 32]);

fn heat_outputs(notes: &[u64], (spend_pub, view_pub): OwnerKeys) -> Vec<BuildCommitmentDestination> {
    notes
        .iter()
        .map(|amount| BuildCommitmentDestination {
            amount: *amount,
            term: HEAT_TERM,
            spend_pub: *spend_pub,
            view_pub: *view_pub,
        })
        .collect()
}

/// What `available` XFG leaves the owner after the fee, from v11 on.
pub(crate) fn xfg_change_outputs(
    available: u64,
    other_outputs: usize,
    fee: u64,
    (spend_pub, view_pub): OwnerKeys,
) -> Result<Vec<BuildDestination>> {
    let change = OutputRules::Notes.settle_change(available, other_outputs, fee)?;
    Ok(change
        .amounts
        .into_iter()
        .map(|amount| BuildDestination { amount, spend_pub: *spend_pub, view_pub: *view_pub })
        .collect())
}

fn remainder(found: u64, spent: u64) -> Result<u64> {
    found.checked_sub(spent).ok_or(SdkError::InsufficientFunds { need: spent, have: found })
}

pub(crate) fn checked_total(mut amounts: impl Iterator<Item = u64>) -> Result<u64> {
    amounts
        .try_fold(0u64, |sum, amount| sum.checked_add(amount))
        .ok_or_else(|| SdkError::Serialization("amount overflow".into()))
}

pub(crate) fn xfg_total(inputs: &[SpendableOutput]) -> Result<u64> {
    checked_total(inputs.iter().map(|input| input.amount))
}

fn heat_total(deposits: &[CommitmentDeposit]) -> Result<u64> {
    checked_total(deposits.iter().map(|deposit| deposit.amount))
}

/// A signed, serializable transaction.
#[derive(Debug, Clone)]
pub struct BuiltTransaction {
    pub tx: Transaction,
    /// Hash of the serialized transaction (getObjectHash of the full tx).
    pub tx_hash: [u8; 32],
    /// Prefix hash — what the ring signatures actually sign.
    pub prefix_hash: [u8; 32],
    pub serialized: Vec<u8>,
}

/// Coin selection: port of WalletTransactionSender::selectTransfersToSend.
/// Shuffles the available outputs, buckets them by decimal digit count
/// (base10 buckets), and takes one from each bucket per round until the
/// needed amount is reached. Outputs at or below `dust` are never selected.
pub fn select_inputs(
    available: &[SpendableOutput],
    needed_money: u64,
    dust: u64,
    rng: &mut impl RngCore,
) -> (Vec<SpendableOutput>, u64) {
    use rand::seq::SliceRandom;

    let mut outputs: Vec<&SpendableOutput> =
        available.iter().filter(|o| o.amount > dust).collect();
    outputs.shuffle(rng);

    // BTreeMap instead of the C++ unordered_map: the bucket iteration order
    // is otherwise randomized per process (HashMap RandomState), which would
    // make coin selection nondeterministic. Privacy comes from the shuffle
    // above; bucket order itself does not need to be secret.
    let mut buckets: BTreeMap<usize, Vec<&SpendableOutput>> = BTreeMap::new();
    for output in outputs {
        let digits = digits_of(output.amount);
        buckets.entry(digits).or_default().push(output);
    }

    let mut selected: Vec<SpendableOutput> = Vec::new();
    let mut found_money = 0u64;

    while found_money < needed_money && !buckets.is_empty() {
        let keys: Vec<usize> = buckets.keys().copied().collect();
        for key in keys {
            let bucket = buckets.get_mut(&key).unwrap();
            if bucket.is_empty() {
                buckets.remove(&key);
                continue;
            }
            if found_money < needed_money {
                let out = bucket.pop().unwrap();
                found_money += out.amount;
                selected.push(out.clone());
            }
        }
    }

    (selected, found_money)
}

fn digits_of(mut amount: u64) -> usize {
    let mut d = 1;
    while amount >= 10 {
        amount /= 10;
        d += 1;
    }
    d
}

/// suite refuses a commitment input or output below version 2.
fn transaction_version(inputs: &[TxInput], has_commitment_outputs: bool) -> u8 {
    let spends_commitments = inputs.iter().any(|input| matches!(input, TxInput::CommitmentSpend(_)));
    if has_commitment_outputs || spends_commitments {
        crate::serialization::TX_VERSION_2
    } else {
        crate::serialization::TX_VERSION_1
    }
}

/// Port of decompose_amount_into_digits:
/// 62387455827 -> chunks [7000000, 80000000, 300000000, 2000000000,
/// 60000000000] with dust 455827 (<= dust_threshold).
/// Returns the non-dust chunks and the dust remainder (0 if none).
pub fn decompose_amount(amount: u64, dust_threshold: u64) -> (Vec<u64>, u64) {
    let mut chunks = Vec::new();
    let mut dust = 0u64;
    let mut dust_emitted = false;
    let mut dust_out = 0u64;
    let mut order: u64 = 1;
    let mut remaining = amount;

    while remaining != 0 {
        let chunk = (remaining % 10) * order;
        remaining /= 10;
        order *= 10;

        if dust + chunk <= dust_threshold {
            dust += chunk;
        } else {
            if !dust_emitted && dust != 0 {
                dust_out = dust;
                dust_emitted = true;
            }
            if chunk != 0 {
                chunks.push(chunk);
            }
        }
    }
    if !dust_emitted && dust != 0 {
        dust_out = dust;
    }
    (chunks, dust_out)
}

/// Serialize just the inputs vector (used for the deterministic tx key:
/// `r = Hs(viewSecret || getObjectHash(tx.inputs))`), matching
/// CryptoNoteFormatUtils.cpp generateDeterministicTransactionKeys.
fn inputs_hash(inputs: &[TxInput]) -> [u8; 32] {
    let bytes = serialize_inputs(inputs);
    fuego_crypto::cn_fast_hash(&bytes)
}

/// A wallet's view secret, the seed of its transaction keys. A type of its own
/// because the view public key has the same 32 bytes: seeded with that, a
/// transaction key is computable by anyone who has the sender's address.
#[derive(Clone, zeroize::Zeroize, zeroize::ZeroizeOnDrop)]
pub struct ViewSecretKey([u8; 32]);

impl ViewSecretKey {
    pub fn new(secret: [u8; 32]) -> Self {
        Self(secret)
    }
}

impl std::ops::Deref for ViewSecretKey {
    type Target = [u8; 32];
    fn deref(&self) -> &[u8; 32] {
        &self.0
    }
}

/// Generate the deterministic transaction key pair from the inputs hash and
/// the sender's view secret key: r = Hs(viewSecret || inputsHash), R = r*G.
fn deterministic_tx_key(view_secret: &ViewSecretKey, inputs: &[TxInput]) -> ([u8; 32], [u8; 32]) {
    tx_key_from_seed(view_secret, inputs)
}

fn tx_key_from_seed(seed: &[u8; 32], inputs: &[TxInput]) -> ([u8; 32], [u8; 32]) {
    let mut buf = Vec::with_capacity(64);
    buf.extend_from_slice(seed);
    buf.extend_from_slice(&inputs_hash(inputs));
    let r = hash_to_scalar(&buf);
    let mut point = GeP3::default();
    ge_scalarmult_base(&mut point, &r);
    let mut r_pub = [0u8; 32];
    ge_p3_tobytes(&mut r_pub, &point);
    (r, r_pub)
}

const TX_EXTRA_JANUS_BASE: u8 = 0x09;

/// Port of suite's janusFillerForTxSecret.
fn janus_filler(tx_secret: &[u8; 32]) -> [u8; 32] {
    let mut preimage = b"FuegoJanusFiller".to_vec();
    preimage.extend_from_slice(tx_secret);
    secret_key_to_public_key(&hash_to_scalar(&preimage))
}

pub const MAINNET_V11_HEIGHT: u64 = 1_111_111;
const TESTNET_V11_HEIGHT: u64 = 30;

/// Whether a transaction entering the block at `next_height` carries a janus
/// base: refused up to the V11 height, required of XFG inputs from 720 blocks
/// after it. Hearth transactions exist only above that height and always do.
pub fn takes_janus_base(next_height: u64, testnet: bool) -> bool {
    next_height > if testnet { TESTNET_V11_HEIGHT } else { MAINNET_V11_HEIGHT }
}

fn append_janus_filler(extra: &mut Vec<u8>, tx_secret: &[u8; 32]) {
    extra.push(TX_EXTRA_JANUS_BASE);
    extra.push(1);
    extra.extend_from_slice(&janus_filler(tx_secret));
}

/// Assemble a signed transaction.
///
/// * `inputs`: selected spendable outputs (must be sorted by amount
///   ascending before calling — see [`prepare_inputs`]).
/// * `destinations`: outputs to build (recipient amounts + change chunks +
///   dust remainder, in any order; they are sorted by amount here, matching
///   constructTransaction).
/// * `view_secret`: this wallet's view secret key, the seed of the
///   deterministic tx key r = Hs(viewSecret || inputsHash)
///   (generateDeterministicTransactionKeys). Every builder takes the secret:
///   seeded with the public view key, r is computable by anyone who knows
///   the sender's address.
/// * `decoys`: per-input decoy lists (each must be exactly `mixin` entries).
/// * `fee`: flat fee (>= MINIMUM_FEE).
/// * `unlock_time`: transaction-level timestamp lock (0 = none).
/// * `janus_base`: see [`takes_janus_base`].
pub fn build_transaction(
    inputs: &[SpendableOutput],
    destinations: &[BuildDestination],
    view_secret: &ViewSecretKey,
    fee: u64,
    mixin: usize,
    decoys: &[Vec<DecoyEntry>],
    unlock_time: u64,
    janus_base: bool,
    rng: &mut impl RngCore,
) -> Result<BuiltTransaction> {
    if inputs.is_empty() {
        return Err(SdkError::InsufficientFunds { need: fee, have: 0 });
    }
    if decoys.len() != inputs.len() {
        return Err(SdkError::Serialization(format!(
            "decoys per input mismatch: {} inputs, {} decoy groups",
            inputs.len(),
            decoys.len()
        )));
    }
    if mixin > MAX_MIXIN {
        return Err(SdkError::Serialization(format!("mixin {} > {}", mixin, MAX_MIXIN)));
    }

    // Assemble the rings first: decoys + real, sorted by global index
    // (prepareKeyInputs). The offsets field carries the absolute global
    // indices of EVERY ring member — its length IS the ring size, which the
    // deserializer uses to count signatures.
    let mut rings: Vec<Vec<(u32, [u8; 32])>> = Vec::with_capacity(inputs.len());
    let mut ring_indices: Vec<Vec<u32>> = Vec::with_capacity(inputs.len());
    for (i, input) in inputs.iter().enumerate() {
        let mut ring: Vec<(u32, [u8; 32])> = decoys[i]
            .iter()
            .map(|d| (d.global_index, d.out_key))
            .collect();
        ring.push((input.global_index, input.output_key));
        ring.sort_by_key(|(idx, _)| *idx);
        ring_indices.push(ring.iter().map(|(idx, _)| *idx).collect());
        rings.push(ring);
    }

    // Build KeyInputs. Global indices are stored absolute and sorted
    // ascending per input; serialization converts to relative differences.
    let mut wire_inputs = Vec::with_capacity(inputs.len());
    for (i, input) in inputs.iter().enumerate() {
        wire_inputs.push(TxInput::Key(KeyInput {
            amount: input.amount,
            offsets: ring_indices[i].clone(),
            key_image: input.key_image,
        }));
    }

    // Deterministic tx key (CryptoNoteFormatUtils.cpp:156).
    let (txkey, txkey_pub) = deterministic_tx_key(view_secret, &wire_inputs); // the key pair is used for output derivation below

    // Outputs, sorted by amount (constructTransaction sorts destinations).
    let mut dests: Vec<BuildDestination> = destinations.to_vec();
    shuffle_then_sort_by_amount(&mut dests, |d| d.amount, rng);

    let mut outputs = Vec::with_capacity(dests.len());
    for (i, dst) in dests.iter().enumerate() {
        let derivation = generate_key_derivation(&dst.view_pub, &txkey)
            .ok_or_else(|| SdkError::Crypto("key derivation failed".into()))?;
        let key = derive_public_key(&derivation, i as u64, &dst.spend_pub)
            .ok_or_else(|| SdkError::Crypto("output key derivation failed".into()))?;
        outputs.push(TxOutput {
            amount: dst.amount,
            target: OutputTarget::Key(key),
        });
    }

    let mut extra = build_extra_with_pubkey(&txkey_pub);
    if janus_base {
        append_janus_filler(&mut extra, &txkey);
    }

    let prefix = TransactionPrefix {
        version: 1,
        unlock_time,
        inputs: wire_inputs,
        outputs,
        extra,
    };
    let prefix_hash = tx_prefix_hash(&prefix);

    // Sign each pre-assembled ring.
    let mut signatures = Vec::with_capacity(inputs.len());
    for (i, input) in inputs.iter().enumerate() {
        let ring = &rings[i];
        let pubs: Vec<[u8; 32]> = ring.iter().map(|(_, k)| *k).collect();
        let sec_index = ring
            .iter()
            .position(|(idx, _)| *idx == input.global_index)
            .ok_or_else(|| SdkError::Crypto("real output index not found in ring".into()))?;

        // Sanity: the secret key must correspond to the real pubkey.
        debug_assert_eq!(
            generate_key_image(&input.output_key, &input.secret_key),
            input.key_image
        );

        let sig = generate_ring_signature(
            &prefix_hash,
            &input.key_image,
            &pubs,
            &input.secret_key,
            sec_index,
            rng,
        )
        .ok_or_else(|| SdkError::Crypto("ring signature generation failed".into()))?;

        #[cfg(debug_assertions)]
        {
            debug_assert!(check_ring_signature(
                &prefix_hash,
                &input.key_image,
                &pubs,
                &sig
            ));
        }
        signatures.push(sig);
    }

    let tx = Transaction {
        prefix,
        signatures,
    };
    let serialized = serialize_tx(&tx);
    let tx_hash = fuego_crypto::cn_fast_hash(&serialized);

    Ok(BuiltTransaction {
        tx,
        tx_hash,
        prefix_hash,
        serialized,
    })
}

/// Prepare inputs the way the daemon wallet does: sort by amount ascending.
pub fn prepare_inputs(mut inputs: Vec<SpendableOutput>) -> Vec<SpendableOutput> {
    inputs.sort_by_key(|i| i.amount);
    inputs
}

/// Derive the one-time secret key for a change output chunk at the given
/// output index (receiver-side derivation, self-spendable).
pub fn change_output_secret(
    view_secret: &[u8; 32],
    txkey_pub: &[u8; 32],
    output_index: u64,
    change_spend_secret: &[u8; 32],
) -> Result<[u8; 32]> {
    let derivation = generate_key_derivation(txkey_pub, view_secret)
        .ok_or_else(|| SdkError::Crypto("change key derivation failed".into()))?;
    derive_secret_key(&derivation, output_index, change_spend_secret)
        .ok_or_else(|| SdkError::Crypto("change secret derivation failed".into()))
}

/// A commitment output being spent (HEAT or CD).
#[derive(Debug, Clone)]
pub struct CommitmentDeposit {
    pub amount: u64,
    pub commit_key: [u8; 32],
    pub key_scalar: [u8; 32],
    pub key_image: [u8; 32],
    pub global_index: u32,
    pub claimed_interest: u64,
}

/// Build and sign a transaction with KeyInputs and a mix of key outputs
/// and commitment outputs. Commitment outputs are serialized FIRST (matching
/// the daemon wallet's addOutput order), so their deposit secrets derive from
/// their position: depositSecret = Hs(D || outputIndex), D = 8*(r*V).
#[allow(clippy::too_many_arguments)]
pub fn build_mixed_output_transaction(
    inputs: &[SpendableOutput],
    decoys: &[Vec<DecoyEntry>],
    mixin: usize,
    commitment_destinations: &[BuildCommitmentDestination],
    key_destinations: &[BuildDestination],
    view_secret: &ViewSecretKey,
    fee: u64,
    extra_extra: &[u8],
    rng: &mut impl RngCore,
) -> Result<BuiltTransaction> {
    if inputs.is_empty() {
        return Err(SdkError::InsufficientFunds { need: fee, have: 0 });
    }
    if decoys.len() != inputs.len() {
        return Err(SdkError::Serialization(format!(
            "decoys per input mismatch: {} inputs, {} decoy groups",
            inputs.len(),
            decoys.len()
        )));
    }
    if mixin > MAX_MIXIN {
        return Err(SdkError::Serialization(format!("mixin {} > {}", mixin, MAX_MIXIN)));
    }
    for (i, group) in decoys.iter().enumerate() {
        if group.len() != mixin {
            return Err(SdkError::Serialization(format!(
                "input {} has {} decoys, expected {}",
                i,
                group.len(),
                mixin
            )));
        }
    }

    // Assemble rings (KeyInput style) for the deterministic tx key.
    let mut rings: Vec<Vec<(u32, [u8; 32])>> = Vec::with_capacity(inputs.len());
    let mut ring_indices: Vec<Vec<u32>> = Vec::with_capacity(inputs.len());
    for (i, input) in inputs.iter().enumerate() {
        let mut ring: Vec<(u32, [u8; 32])> = decoys[i]
            .iter()
            .map(|d| (d.global_index, d.out_key))
            .collect();
        ring.push((input.global_index, input.output_key));
        ring.sort_by_key(|(idx, _)| *idx);
        ring_indices.push(ring.iter().map(|(idx, _)| *idx).collect());
        rings.push(ring);
    }

    let mut wire_inputs = Vec::with_capacity(inputs.len());
    for (i, input) in inputs.iter().enumerate() {
        wire_inputs.push(TxInput::Key(KeyInput {
            amount: input.amount,
            offsets: ring_indices[i].clone(),
            key_image: input.key_image,
        }));
    }

    let (txkey, txkey_pub) = deterministic_tx_key(view_secret, &wire_inputs);
    let view_pub = &secret_key_to_public_key(view_secret);
    let tx_derivation = generate_key_derivation(view_pub, &txkey)
        .ok_or_else(|| SdkError::Crypto("tx key derivation failed".into()))?;

    // Commitment outputs first (daemon wallet order), then key outputs.
    let mut outputs = Vec::with_capacity(commitment_destinations.len() + key_destinations.len());
    let mut out_index = 0usize;
    for cdest in commitment_destinations {
        let dest_derivation = if cdest.view_pub == *view_pub {
            tx_derivation
        } else {
            generate_key_derivation(&cdest.view_pub, &txkey)
                .ok_or_else(|| SdkError::Crypto("dest tx key derivation failed".into()))?
        };
        let commit_key = commitment_key(&dest_derivation, out_index, &cdest.spend_pub)?;
        out_index += 1;
        outputs.push(TxOutput {
            amount: cdest.amount,
            target: OutputTarget::Commitment(CommitmentOutputTarget {
                commit_key,
                term: cdest.term,
            }),
        });
    }

    let mut key_dests: Vec<BuildDestination> = key_destinations.to_vec();
    key_dests.sort_by_key(|d| d.amount);
    for dst in &key_dests {
        let d = generate_key_derivation(&dst.view_pub, &txkey)
            .ok_or_else(|| SdkError::Crypto("key derivation failed".into()))?;
        let key = derive_public_key(&d, out_index as u64, &dst.spend_pub)
            .ok_or_else(|| SdkError::Crypto("output key derivation failed".into()))?;
        out_index += 1;
        outputs.push(TxOutput {
            amount: dst.amount,
            target: OutputTarget::Key(key),
        });
    }

    let mut extra = build_extra_with_pubkey(&txkey_pub);
    extra.extend_from_slice(extra_extra);
    append_janus_filler(&mut extra, &txkey);

    let prefix = TransactionPrefix {
        version: transaction_version(&wire_inputs, !commitment_destinations.is_empty()),
        unlock_time: 0,
        inputs: wire_inputs,
        outputs,
        extra,
    };
    let prefix_hash = tx_prefix_hash(&prefix);

    let mut signatures = Vec::with_capacity(inputs.len());
    for (i, input) in inputs.iter().enumerate() {
        let ring = &rings[i];
        let pubs: Vec<[u8; 32]> = ring.iter().map(|(_, k)| *k).collect();
        let sec_index = ring
            .iter()
            .position(|(idx, _)| *idx == input.global_index)
            .ok_or_else(|| SdkError::Crypto("real output index not found in ring".into()))?;
        let sig = generate_ring_signature(
            &prefix_hash,
            &input.key_image,
            &pubs,
            &input.secret_key,
            sec_index,
            rng,
        )
        .ok_or_else(|| SdkError::Crypto("ring signature generation failed".into()))?;
        signatures.push(sig);
    }

    let tx = Transaction {
        prefix,
        signatures,
    };
    let serialized = serialize_tx(&tx);
    let tx_hash = fuego_crypto::cn_fast_hash(&serialized);

    Ok(BuiltTransaction {
        tx,
        tx_hash,
        prefix_hash,
        serialized,
    })
}

/// Build and sign a HEAT mint: XFG in, `heat_notes` and XFG change out, 0xF5
/// auth. `heat_notes` must add up to what the burn earns.
#[allow(clippy::too_many_arguments)]
pub fn build_mint_transaction(
    inputs: &[SpendableOutput],
    decoys: &[Vec<DecoyEntry>],
    mixin: usize,
    xfg_burned: u64,
    heat_notes: &[u64],
    view_secret: &ViewSecretKey,
    owner: OwnerKeys,
    fee: u64,
    rng: &mut impl RngCore,
) -> Result<BuiltTransaction> {
    let available = remainder(xfg_total(inputs)?, xfg_burned)?;
    let mut extra = Vec::new();
    add_heat_mint_auth_extra(&mut extra, xfg_burned, heat_notes.iter().sum());

    build_mixed_output_transaction(
        inputs,
        decoys,
        mixin,
        &heat_outputs(heat_notes, owner),
        &xfg_change_outputs(available, heat_notes.len(), fee, owner)?,
        view_secret,
        fee,
        &extra,
        rng,
    )
}

/// Build and sign a commitment-spend transaction (CD claim / heat_cd /
/// HEAT transfer): CommitmentSpendInput rings over global commitment
/// indices, using the same MLSAG ring signature.
#[allow(clippy::too_many_arguments)]
pub fn build_commitment_spend_transaction(
    deposits: &[CommitmentDeposit],
    decoys: &[Vec<(u32, [u8; 32])>],
    ring_size: usize,
    key_destinations: &[BuildDestination],
    commitment_destinations: &[BuildCommitmentDestination],
    view_secret: &ViewSecretKey,
    fee: u64,
    extra_extra: &[u8],
    rng: &mut impl RngCore,
) -> Result<BuiltTransaction> {
    if deposits.is_empty() {
        return Err(SdkError::InsufficientFunds { need: fee, have: 0 });
    }
    if decoys.len() != deposits.len() {
        return Err(SdkError::Serialization(format!(
            "decoys per input mismatch: {} deposits, {} decoy groups",
            deposits.len(),
            decoys.len()
        )));
    }

    // Rings: decoys + real sorted by global commitment index.
    let mut rings: Vec<Vec<(u32, [u8; 32])>> = Vec::with_capacity(deposits.len());
    let mut ring_indices: Vec<Vec<u32>> = Vec::with_capacity(deposits.len());
    for (i, deposit) in deposits.iter().enumerate() {
        let mut ring = decoys[i].clone();
        ring.push((deposit.global_index, deposit.commit_key));
        ring.sort_by_key(|(idx, _)| *idx);
        ring_indices.push(ring.iter().map(|(idx, _)| *idx).collect());
        rings.push(ring);
    }

    let mut wire_inputs = Vec::with_capacity(deposits.len());
    for (i, deposit) in deposits.iter().enumerate() {
        wire_inputs.push(TxInput::CommitmentSpend(CommitmentSpendInput {
            amount: deposit.amount,
            offsets: ring_indices[i].clone(),
            key_image: deposit.key_image,
            claimed_interest: deposit.claimed_interest,
        }));
    }

    let (txkey, txkey_pub) = deterministic_tx_key(view_secret, &wire_inputs);

    // Key outputs (payouts + change), sorted by amount.
    let mut key_dests: Vec<BuildDestination> = key_destinations.to_vec();
    key_dests.sort_by_key(|d| d.amount);
    let mut outputs = Vec::with_capacity(key_dests.len() + commitment_destinations.len());
    let mut out_index = 0usize;
    for dst in &key_dests {
        let d = generate_key_derivation(&dst.view_pub, &txkey)
            .ok_or_else(|| SdkError::Crypto("payout derivation failed".into()))?;
        let key = derive_public_key(&d, out_index as u64, &dst.spend_pub)
            .ok_or_else(|| SdkError::Crypto("payout key derivation failed".into()))?;
        outputs.push(TxOutput {
            amount: dst.amount,
            target: OutputTarget::Key(key),
        });
        out_index += 1;
    }
    let view_pub = &secret_key_to_public_key(view_secret);
    let tx_derivation = generate_key_derivation(view_pub, &txkey)
        .ok_or_else(|| SdkError::Crypto("commitment derivation failed".into()))?;
    for cdest in commitment_destinations {
        let dest_derivation = if cdest.view_pub == *view_pub {
            tx_derivation
        } else {
            generate_key_derivation(&cdest.view_pub, &txkey)
                .ok_or_else(|| SdkError::Crypto("dest tx key derivation failed".into()))?
        };
        let commit_key = commitment_key(&dest_derivation, out_index, &cdest.spend_pub)?;
        out_index += 1;
        outputs.push(TxOutput {
            amount: cdest.amount,
            target: OutputTarget::Commitment(CommitmentOutputTarget {
                commit_key,
                term: cdest.term,
            }),
        });
    }

    let mut extra = build_extra_with_pubkey(&txkey_pub);
    extra.extend_from_slice(extra_extra);

    let prefix = TransactionPrefix {
        version: transaction_version(&wire_inputs, !commitment_destinations.is_empty()),
        unlock_time: 0,
        inputs: wire_inputs,
        outputs,
        extra,
    };
    let prefix_hash = tx_prefix_hash(&prefix);

    let mut signatures = Vec::with_capacity(deposits.len());
    for (i, deposit) in deposits.iter().enumerate() {
        let ring = &rings[i];
        let pubs: Vec<[u8; 32]> = ring.iter().map(|(_, k)| *k).collect();
        let sec_index = ring
            .iter()
            .position(|(idx, _)| *idx == deposit.global_index)
            .ok_or_else(|| SdkError::Crypto("real commitment index not found in ring".into()))?;
        debug_assert!(pubs.len() >= ring_size.min(1));
        let sig = generate_ring_signature(
            &prefix_hash,
            &deposit.key_image,
            &pubs,
            &deposit.key_scalar,
            sec_index,
            rng,
        )
        .ok_or_else(|| SdkError::Crypto("commitment ring signature failed".into()))?;
        signatures.push(sig);
    }

    let tx = Transaction {
        prefix,
        signatures,
    };
    let serialized = serialize_tx(&tx);
    let tx_hash = fuego_crypto::cn_fast_hash(&serialized);

    Ok(BuiltTransaction {
        tx,
        tx_hash,
        prefix_hash,
        serialized,
    })
}

/// A pool-side commitment output with an explicit commit key (the Hearth
/// pool commit key). Used for limit-order deposits; the pool spends it.
#[derive(Debug, Clone)]
pub struct BuildPoolCommitmentDestination {
    pub amount: u64,
    pub commit_key: [u8; 32],
    pub term: u32,
}

/// Assemble outputs and sign a transaction from pre-built wire inputs and
/// per-input ring signers (public keys, real index, key image, secret scalar).
#[allow(clippy::too_many_arguments)]
fn assemble_outputs_and_sign(
    wire_inputs: &[TxInput],
    signers: &[RingSigner],
    commitment_destinations: &[BuildCommitmentDestination],
    key_destinations: &[BuildDestination],
    pool_destinations: &[BuildPoolCommitmentDestination],
    view_secret: &ViewSecretKey,
    extra_extra: &[u8],
    rng: &mut impl RngCore,
) -> Result<BuiltTransaction> {
    assemble_outputs_with_extra(
        wire_inputs,
        signers,
        commitment_destinations,
        key_destinations,
        pool_destinations,
        view_secret,
        |_, _| Ok(extra_extra.to_vec()),
        rng,
    )
}

/// Like `assemble_outputs_and_sign`, for an extra that signs over the outputs.
#[allow(clippy::too_many_arguments)]
pub(crate) fn assemble_outputs_with_extra<R: RngCore>(
    wire_inputs: &[TxInput],
    signers: &[RingSigner],
    commitment_destinations: &[BuildCommitmentDestination],
    key_destinations: &[BuildDestination],
    pool_destinations: &[BuildPoolCommitmentDestination],
    view_secret: &ViewSecretKey,
    extra_for: impl FnOnce(&[TxOutput], &mut R) -> Result<Vec<u8>>,
    rng: &mut R,
) -> Result<BuiltTransaction> {
    let (txkey, txkey_pub) = deterministic_tx_key(view_secret, wire_inputs);
    let view_pub = &secret_key_to_public_key(view_secret);
    let tx_derivation = generate_key_derivation(view_pub, &txkey)
        .ok_or_else(|| SdkError::Crypto("tx key derivation failed".into()))?;

    // Commitment outputs first (daemon wallet order), then key outputs.
    let mut outputs = Vec::with_capacity(
        commitment_destinations.len() + key_destinations.len() + pool_destinations.len(),
    );
    let mut out_index = 0usize;
    for cdest in commitment_destinations {
        let dest_derivation = if cdest.view_pub == *view_pub {
            tx_derivation
        } else {
            generate_key_derivation(&cdest.view_pub, &txkey)
                .ok_or_else(|| SdkError::Crypto("dest tx key derivation failed".into()))?
        };
        let commit_key = commitment_key(&dest_derivation, out_index, &cdest.spend_pub)?;
        out_index += 1;
        outputs.push(TxOutput {
            amount: cdest.amount,
            target: OutputTarget::Commitment(CommitmentOutputTarget {
                commit_key,
                term: cdest.term,
            }),
        });
    }
    for pdest in pool_destinations {
        outputs.push(TxOutput {
            amount: pdest.amount,
            target: OutputTarget::Commitment(CommitmentOutputTarget {
                commit_key: pdest.commit_key,
                term: pdest.term,
            }),
        });
        out_index += 1;
    }

    let mut key_dests: Vec<BuildDestination> = key_destinations.to_vec();
    key_dests.sort_by_key(|d| d.amount);
    for dst in &key_dests {
        let d = generate_key_derivation(&dst.view_pub, &txkey)
            .ok_or_else(|| SdkError::Crypto("key derivation failed".into()))?;
        let key = derive_public_key(&d, out_index as u64, &dst.spend_pub)
            .ok_or_else(|| SdkError::Crypto("output key derivation failed".into()))?;
        out_index += 1;
        outputs.push(TxOutput {
            amount: dst.amount,
            target: OutputTarget::Key(key),
        });
    }

    let mut extra = build_extra_with_pubkey(&txkey_pub);
    extra.extend_from_slice(&extra_for(&outputs, rng)?);
    append_janus_filler(&mut extra, &txkey);

    let prefix = TransactionPrefix {
        version: transaction_version(wire_inputs, !commitment_destinations.is_empty() || !pool_destinations.is_empty()),
        unlock_time: 0,
        inputs: wire_inputs.to_vec(),
        outputs,
        extra,
    };
    let prefix_hash = tx_prefix_hash(&prefix);

    let mut signatures = Vec::with_capacity(signers.len());
    for (pubs, sec_index, key_image, secret_key) in signers {
        let sig = generate_ring_signature(
            &prefix_hash,
            key_image,
            pubs,
            secret_key,
            *sec_index,
            rng,
        )
        .ok_or_else(|| SdkError::Crypto("ring signature generation failed".into()))?;
        signatures.push(sig);
    }

    let tx = Transaction {
        prefix,
        signatures,
    };
    let serialized = serialize_tx(&tx);
    let tx_hash = fuego_crypto::cn_fast_hash(&serialized);

    Ok(BuiltTransaction {
        tx,
        tx_hash,
        prefix_hash,
        serialized,
    })
}

/// One ring signer: ring public keys, real index, key image, secret scalar.
pub(crate) type RingSigner = (Vec<[u8; 32]>, usize, [u8; 32], [u8; 32]);

/// Key inputs and their signers. Each ring is the decoys plus the real
/// output, sorted by global index (prepareKeyInputs).
pub(crate) fn key_inputs_with_signers(
    inputs: &[SpendableOutput],
    decoys: &[Vec<DecoyEntry>],
) -> Result<(Vec<TxInput>, Vec<RingSigner>)> {
    if decoys.len() != inputs.len() {
        return Err(SdkError::Serialization(format!(
            "xfg decoys per input mismatch: {} inputs, {} decoy groups",
            inputs.len(),
            decoys.len()
        )));
    }
    let mut wire = Vec::with_capacity(inputs.len());
    let mut signers = Vec::with_capacity(inputs.len());
    for (input, group) in inputs.iter().zip(decoys) {
        let mut ring: Vec<(u32, [u8; 32])> = group.iter().map(|d| (d.global_index, d.out_key)).collect();
        ring.push((input.global_index, input.output_key));
        ring.sort_by_key(|(idx, _)| *idx);
        let sec_index = ring
            .iter()
            .position(|(idx, _)| *idx == input.global_index)
            .ok_or_else(|| SdkError::Crypto("real output index not found in ring".into()))?;
        wire.push(TxInput::Key(KeyInput {
            amount: input.amount,
            offsets: ring.iter().map(|(idx, _)| *idx).collect(),
            key_image: input.key_image,
        }));
        signers.push((ring.iter().map(|(_, k)| *k).collect(), sec_index, input.key_image, input.secret_key));
    }
    Ok((wire, signers))
}

/// Commitment-spend inputs and their signers, rings built as for key inputs.
fn commitment_inputs_with_signers(
    deposits: &[CommitmentDeposit],
    decoys: &[Vec<(u32, [u8; 32])>],
) -> Result<(Vec<TxInput>, Vec<RingSigner>)> {
    if decoys.len() != deposits.len() {
        return Err(SdkError::Serialization(format!(
            "commitment decoys per deposit mismatch: {} deposits, {} decoy groups",
            deposits.len(),
            decoys.len()
        )));
    }
    let mut wire = Vec::with_capacity(deposits.len());
    let mut signers = Vec::with_capacity(deposits.len());
    for (deposit, group) in deposits.iter().zip(decoys) {
        let mut ring = group.clone();
        ring.push((deposit.global_index, deposit.commit_key));
        ring.sort_by_key(|(idx, _)| *idx);
        let sec_index = ring
            .iter()
            .position(|(idx, _)| *idx == deposit.global_index)
            .ok_or_else(|| SdkError::Crypto("real commitment index not found in ring".into()))?;
        wire.push(TxInput::CommitmentSpend(CommitmentSpendInput {
            amount: deposit.amount,
            offsets: ring.iter().map(|(idx, _)| *idx).collect(),
            key_image: deposit.key_image,
            claimed_interest: deposit.claimed_interest,
        }));
        signers.push((ring.iter().map(|(_, k)| *k).collect(), sec_index, deposit.key_image, deposit.key_scalar));
    }
    Ok((wire, signers))
}

/// Build and sign a spend of commitment outputs (HEAT, CDs) whose network
/// fee is paid in XFG.
///
/// suite's block validation (`Blockchain::pushBlock`, v10+) conserves HEAT
/// and LP exactly in every transaction except declared conversions; only XFG
/// can leave as a fee. A HEAT transfer whose fee comes out of HEAT is accepted
/// by the mempool (it checks the combined sum) and then invalidates any block
/// that includes it.
///
/// `commitment_destinations` must equal the commitment inputs plus claimed
/// interest, less any amount a tag in `extra_extra` burns (treasury fund).
/// `fee_inputs` pay the fee, `fee` or more as the output count requires; their
/// change goes to `xfg_change_keys`.
#[allow(clippy::too_many_arguments)]
pub fn build_commitment_spend_xfg_fee_transaction(
    deposits: &[CommitmentDeposit],
    decoys: &[Vec<(u32, [u8; 32])>],
    fee_inputs: &[SpendableOutput],
    fee_decoys: &[Vec<DecoyEntry>],
    commitment_destinations: &[BuildCommitmentDestination],
    xfg_change_keys: OwnerKeys,
    view_secret: &ViewSecretKey,
    fee: u64,
    extra_extra: &[u8],
    rng: &mut impl RngCore,
) -> Result<BuiltTransaction> {
    if deposits.is_empty() {
        return Err(SdkError::Serialization("no commitment inputs".into()));
    }
    let mut commitment_destinations = commitment_destinations.to_vec();
    shuffle_then_sort_by_amount(&mut commitment_destinations, |d| d.amount, rng);
    let key_dests = xfg_change_outputs(
        xfg_total(fee_inputs)?,
        commitment_destinations.len(),
        fee,
        xfg_change_keys,
    )?;

    let (mut wire_inputs, mut signers) = key_inputs_with_signers(fee_inputs, fee_decoys)?;
    let (c_inputs, c_signers) = commitment_inputs_with_signers(deposits, decoys)?;
    wire_inputs.extend(c_inputs);
    signers.extend(c_signers);

    assemble_outputs_and_sign(
        &wire_inputs,
        &signers,
        &commitment_destinations,
        &key_dests,
        &[],
        view_secret,
        extra_extra,
        rng,
    )
}

/// Build and sign an AMM swap XFG→HEAT (direction 0): XFG in, `heat_notes` and
/// XFG change out, 0xF6 auth. The pool pays exactly the sum of `heat_notes`.
#[allow(clippy::too_many_arguments)]
pub fn build_swap_xfg_to_heat_transaction(
    inputs: &[SpendableOutput],
    decoys: &[Vec<DecoyEntry>],
    mixin: usize,
    input_amount: u64,
    heat_notes: &[u64],
    min_output: u64,
    owner: OwnerKeys,
    view_secret: &ViewSecretKey,
    fee: u64,
    rng: &mut impl RngCore,
) -> Result<BuiltTransaction> {
    let available = remainder(xfg_total(inputs)?, input_amount)?;
    let mut extra = Vec::new();
    add_amm_swap_auth_extra(&mut extra, 0, input_amount, heat_notes.iter().sum(), min_output);

    build_mixed_output_transaction(
        inputs,
        decoys,
        mixin,
        &heat_outputs(heat_notes, owner),
        &xfg_change_outputs(available, heat_notes.len(), fee, owner)?,
        view_secret,
        fee,
        &extra,
        rng,
    )
}

/// Build and sign an AMM swap HEAT→XFG (direction 1): HEAT in, XFG and HEAT
/// change out, 0xF6 auth. The XFG fee comes out of `xfg_received`: HEAT must
/// balance exactly.
#[allow(clippy::too_many_arguments)]
pub fn build_swap_heat_to_xfg_transaction(
    deposits: &[CommitmentDeposit],
    decoys: &[Vec<(u32, [u8; 32])>],
    ring_size: usize,
    input_amount: u64,
    xfg_received: u64,
    min_output: u64,
    owner: OwnerKeys,
    largest_heat_note: u64,
    view_secret: &ViewSecretKey,
    fee: u64,
    rng: &mut impl RngCore,
) -> Result<BuiltTransaction> {
    let heat_change = remainder(heat_total(deposits)?, input_amount)?;
    let heat_change = exact_heat_notes(heat_change, largest_heat_note)?;
    let mut extra = Vec::new();
    add_amm_swap_auth_extra(&mut extra, 1, input_amount, xfg_received, min_output);

    build_commitment_spend_transaction(
        deposits,
        decoys,
        ring_size,
        &xfg_change_outputs(xfg_received, heat_change.len(), fee, owner)?,
        &heat_outputs(&heat_change, owner),
        view_secret,
        fee,
        &extra,
        rng,
    )
}

/// Build and sign an LP add (Hearth liquidity deposit): XFG and HEAT in, one LP
/// output (DEPOSIT_TERM_LP) plus XFG and HEAT change out, 0xF7 auth declaring
/// the deposited amounts and shares.
#[allow(clippy::too_many_arguments)]
pub fn build_lp_add_transaction(
    xfg_inputs: &[SpendableOutput],
    xfg_decoys: &[Vec<DecoyEntry>],
    heat_deposits: &[CommitmentDeposit],
    heat_decoys: &[Vec<(u32, [u8; 32])>],
    amount_xfg: u64,
    amount_heat: u64,
    lp_shares: u64,
    largest_heat_note: u64,
    view_secret: &ViewSecretKey,
    owner: OwnerKeys,
    fee: u64,
    rng: &mut impl RngCore,
) -> Result<BuiltTransaction> {
    let available = remainder(xfg_total(xfg_inputs)?, amount_xfg)?;
    let heat_change = remainder(heat_total(heat_deposits)?, amount_heat)?;

    let (mut wire_inputs, mut signers) = key_inputs_with_signers(xfg_inputs, xfg_decoys)?;
    let (c_inputs, c_signers) = commitment_inputs_with_signers(heat_deposits, heat_decoys)?;
    wire_inputs.extend(c_inputs);
    signers.extend(c_signers);

    let (spend_pub, view_pub) = owner;
    let mut commitment_dests = vec![BuildCommitmentDestination {
        amount: lp_shares,
        term: crate::serialization::DEPOSIT_TERM_LP,
        spend_pub: *spend_pub,
        view_pub: *view_pub,
    }];
    commitment_dests.extend(heat_outputs(&exact_heat_notes(heat_change, largest_heat_note)?, owner));

    let mut extra = Vec::new();
    add_lp_add_auth_extra(&mut extra, amount_xfg, amount_heat, lp_shares);

    assemble_outputs_and_sign(
        &wire_inputs,
        &signers,
        &commitment_dests,
        &xfg_change_outputs(available, commitment_dests.len(), fee, owner)?,
        &[],
        view_secret,
        &extra,
        rng,
    )
}

/// Build and sign an LP remove: LP outputs burned, XFG and HEAT out. The 0xF8
/// auth declares exactly what the pool pays out; the XFG fee comes out of
/// `payout_xfg`.
#[allow(clippy::too_many_arguments)]
pub fn build_lp_remove_transaction(
    deposits: &[CommitmentDeposit],
    decoys: &[Vec<(u32, [u8; 32])>],
    ring_size: usize,
    payout_xfg: u64,
    payout_heat: u64,
    largest_heat_note: u64,
    view_secret: &ViewSecretKey,
    owner: OwnerKeys,
    fee: u64,
    rng: &mut impl RngCore,
) -> Result<BuiltTransaction> {
    let heat_notes = exact_heat_notes(payout_heat, largest_heat_note)?;
    let mut extra = Vec::new();
    add_lp_remove_auth_extra(&mut extra, heat_total(deposits)?, payout_xfg, payout_heat);

    build_commitment_spend_transaction(
        deposits,
        decoys,
        ring_size,
        &xfg_change_outputs(payout_xfg, heat_notes.len(), fee, owner)?,
        &heat_outputs(&heat_notes, owner),
        view_secret,
        fee,
        &extra,
        rng,
    )
}

/// HEAT leaving the pool to its owner: notes, and what none can carry as a dust
/// declaration for the extra.
pub(crate) fn heat_payout(
    amount: u64,
    largest_heat_note: u64,
    owner: OwnerKeys,
) -> Result<(Vec<BuildCommitmentDestination>, Vec<u8>)> {
    let (notes, dust) = split_heat(amount, largest_heat_note)?;
    let mut extra = Vec::new();
    if dust > 0 {
        add_heat_dust_extra(&mut extra, dust);
    }
    Ok((heat_outputs(&notes, owner), extra))
}

/// Build and sign a limit-order deposit (place_order): XFG KeyInputs in,
/// one pool-commitment output (pool commit key, POOL term) + XFG change,
/// 0xFB limit-deposit extra with orderId/addressHash.
#[allow(clippy::too_many_arguments)]
pub fn build_place_order_transaction(
    inputs: &[SpendableOutput],
    decoys: &[Vec<DecoyEntry>],
    side: u8,
    amount: u64,
    target_price: u64,
    expiration: u32,
    order_id: &[u8; 32],
    address_hash: &[u8; 32],
    pool_key: &[u8; 32],
    owner: OwnerKeys,
    view_secret: &ViewSecretKey,
    fee: u64,
    rng: &mut impl RngCore,
) -> Result<BuiltTransaction> {
    let available = remainder(xfg_total(inputs)?, amount)?;

    // side 1 (SELL XFG) deposits XFG into the pool; side 0 (BUY XFG)
    // deposits HEAT.
    let pool_term = if side == 1 {
        crate::serialization::DEPOSIT_TERM_POOL_XFG
    } else {
        crate::serialization::DEPOSIT_TERM_POOL_HEAT
    };
    let pool_dests = vec![BuildPoolCommitmentDestination {
        amount,
        commit_key: *pool_key,
        term: pool_term,
    }];

    let mut extra = Vec::new();
    add_limit_deposit_extra(
        &mut extra,
        side,
        amount,
        target_price,
        expiration,
        order_id,
        address_hash,
    );

    let (wire_inputs, signers) = key_inputs_with_signers(inputs, decoys)?;
    assemble_outputs_and_sign(
        &wire_inputs,
        &signers,
        &[],
        &xfg_change_outputs(available, pool_dests.len(), fee, owner)?,
        &pool_dests,
        view_secret,
        &extra,
        rng,
    )
}

#[cfg(test)]
mod janus_tests {
    use super::*;

    #[test]
    fn totals_that_do_not_fit_are_refused() {
        assert_eq!(checked_total([1, 2].into_iter()).unwrap(), 3);
        assert!(checked_total([u64::MAX, 1].into_iter()).is_err());
    }

    #[test]
    fn the_filler_matches_suite() {
        let mut tx_secret = [0u8; 32];
        tx_secret[0] = 7;
        assert_eq!(
            hex::encode(janus_filler(&tx_secret)),
            "842703cbc060b5b1cca9efab2d27d9fe45d628d2e2492d031a59d6880205c763"
        );
    }
}
