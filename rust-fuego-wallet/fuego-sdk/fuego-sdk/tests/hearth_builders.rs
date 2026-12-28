//! Hearth transactions must balance the way `checkTransactionSettlement`
//! requires: XFG leaves only as the fee, HEAT and LP exactly.

use fuego_crypto::ring::{generate_key_image, hash_to_scalar, secret_key_to_public_key};
use fuego_sdk::serialization::{OutputTarget, HEAT_TERM};
use fuego_sdk::transaction_builder::{
    decompose_heat_into_bills,    build_lp_add_transaction, build_lp_remove_transaction, build_swap_heat_to_xfg_transaction,
    build_swap_xfg_to_heat_transaction, BuiltTransaction, CommitmentDeposit, DecoyEntry,
    SpendableOutput, ViewSecretKey, MINIMUM_FEE,
};
use rand::rngs::StdRng;
use rand::SeedableRng;

const COIN: u64 = 10_000_000;

fn deposit(amount: u64, tag: u8, global_index: u32) -> CommitmentDeposit {
    let key_scalar = hash_to_scalar(&[tag]);
    let commit_key = secret_key_to_public_key(&key_scalar);
    CommitmentDeposit {
        amount,
        commit_key,
        key_scalar,
        key_image: generate_key_image(&commit_key, &key_scalar),
        global_index,
        claimed_interest: 0,
    }
}

fn ring() -> Vec<(u32, [u8; 32])> {
    vec![(1, secret_key_to_public_key(&hash_to_scalar(b"decoy")))]
}

fn key_total(built: &BuiltTransaction) -> u64 {
    built
        .tx
        .prefix
        .outputs
        .iter()
        .filter(|o| matches!(o.target, OutputTarget::Key(_)))
        .map(|o| o.amount)
        .sum()
}

fn commitment_total(built: &BuiltTransaction, term: u32) -> u64 {
    built
        .tx
        .prefix
        .outputs
        .iter()
        .filter(|o| matches!(&o.target, OutputTarget::Commitment(c) if c.term == term))
        .map(|o| o.amount)
        .sum()
}

fn wallet() -> ([u8; 32], [u8; 32], [u8; 32]) {
    let view_secret = hash_to_scalar(b"view");
    (
        secret_key_to_public_key(&hash_to_scalar(b"spend")),
        secret_key_to_public_key(&view_secret),
        view_secret,
    )
}

#[test]
fn heat_to_xfg_pays_the_fee_from_the_xfg_received() {
    let (spend, view, view_secret) = wallet();
    let built = build_swap_heat_to_xfg_transaction(
        &[deposit(5 * COIN, 1, 7)],
        &[ring()],
        1,
        3 * COIN,
        20 * COIN,
        19 * COIN,
        (&spend, &view),
        2 * COIN,
        &ViewSecretKey::new(view_secret),
        MINIMUM_FEE,
        &mut StdRng::seed_from_u64(1),
    )
    .unwrap();

    assert_eq!(key_total(&built), 20 * COIN - MINIMUM_FEE);
    assert_eq!(commitment_total(&built, HEAT_TERM), 2 * COIN);
}

#[test]
fn lp_remove_declares_the_payout_and_takes_the_fee_from_it() {
    let (spend, view, view_secret) = wallet();
    let built = build_lp_remove_transaction(
        &[deposit(100, 1, 7)],
        &[ring()],
        1,
        100,
        80 * COIN,
        10 * COIN,
        &ViewSecretKey::new(view_secret),
        (&spend, &view),
        MINIMUM_FEE,
        &mut StdRng::seed_from_u64(1),
    )
    .unwrap();

    assert_eq!(key_total(&built), 80 * COIN - MINIMUM_FEE);
    assert_eq!(commitment_total(&built, HEAT_TERM), 10 * COIN);
    let auth = &built.tx.prefix.extra[33..];
    assert_eq!(auth[9..17], (80 * COIN).to_le_bytes());
    assert_eq!(auth[17..25], (10 * COIN).to_le_bytes());
}

#[test]
fn what_no_bill_covers_leaves_the_bills_whole() {
    let bills = decompose_heat_into_bills(15_275_311);
    assert_eq!(bills, [10_000_000, 5_000_000, 275_311]);
    assert_eq!(decompose_heat_into_bills(275_311), [275_311]);
    assert!(decompose_heat_into_bills(0).is_empty());
}

#[test]
fn a_heat_spend_without_heat_change_is_still_version_two() {
    let (spend, view, view_secret) = wallet();
    let built = build_swap_heat_to_xfg_transaction(
        &[deposit(3 * COIN, 1, 7)],
        &[ring()],
        1,
        3 * COIN,
        20 * COIN,
        19 * COIN,
        (&spend, &view),
        0,
        &ViewSecretKey::new(view_secret),
        MINIMUM_FEE,
        &mut StdRng::seed_from_u64(1),
    )
    .unwrap();
    assert_eq!(built.tx.prefix.version, fuego_sdk::serialization::TX_VERSION_2);
}

fn xfg_output(amount: u64) -> SpendableOutput {
    let secret_key = hash_to_scalar(b"xfg");
    let output_key = secret_key_to_public_key(&secret_key);
    SpendableOutput {
        amount,
        output_key,
        secret_key,
        key_image: generate_key_image(&output_key, &secret_key),
        global_index: 7,
        tx_hash: [0; 32],
        output_position: 0,
    }
}

fn xfg_ring() -> Vec<DecoyEntry> {
    vec![DecoyEntry {
        global_index: 1,
        out_key: secret_key_to_public_key(&hash_to_scalar(b"decoy")),
    }]
}

fn carries_one_janus_base(built: &BuiltTransaction) -> bool {
    let extra = &built.tx.prefix.extra;
    extra.len() > 34 && extra[extra.len() - 34..extra.len() - 32] == [0x09, 1]
}

/// Mint and the XFG to HEAT swap share one assembler; liquidity and limit
/// orders share the other.
#[test]
fn every_xfg_spend_on_hearth_carries_a_janus_base() {
    let (spend, view, view_secret) = wallet();
    let mut rng = StdRng::seed_from_u64(1);

    let swap = build_swap_xfg_to_heat_transaction(
        &[xfg_output(20 * COIN)],
        &[xfg_ring()],
        1,
        10 * COIN,
        COIN,
        COIN,
        (&spend, &view),
        &ViewSecretKey::new(view_secret),
        MINIMUM_FEE,
        &mut rng,
    )
    .unwrap();
    assert!(carries_one_janus_base(&swap));

    let add = build_lp_add_transaction(
        &[xfg_output(20 * COIN)],
        &[xfg_ring()],
        &[deposit(COIN, 2, 3)],
        &[ring()],
        1,
        10 * COIN,
        COIN,
        1_000,
        10 * COIN - MINIMUM_FEE,
        0,
        &ViewSecretKey::new(view_secret),
        (&spend, &view),
        MINIMUM_FEE,
        &mut rng,
    )
    .unwrap();
    assert!(carries_one_janus_base(&add));
}
