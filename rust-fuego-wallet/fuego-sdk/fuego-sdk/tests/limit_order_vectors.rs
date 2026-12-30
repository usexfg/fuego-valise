//! Limit order bytes against vectors printed by fuego-suite's
//! `TransactionExtra.cpp`, compiled from the pinned submodule.

use fuego_crypto::ring::{check_signature, hash_to_scalar, secret_key_to_public_key};
use fuego_sdk::limit_order::*;
use fuego_sdk::notes::{OutputRules, LARGEST_HEAT_NOTE_AT_LAUNCH};
use fuego_sdk::serialization::{
    add_limit_deposit_extra, CommitmentOutputTarget, OutputTarget, TxOutput, TX_EXTRA_HEAT_DUST, HEAT_TERM,
};
use fuego_sdk::transaction_builder::{
    BuiltTransaction, DecoyEntry, SpendableOutput, ViewSecretKey, MINIMUM_FEE,
};
use rand::rngs::StdRng;
use rand::SeedableRng;

const COIN: u64 = 10_000_000;

const SPEND_PUBLIC: &str = "543a524fd2f783d3efaee132d893a132dc107a5fb7a77cc65211d74a10ff020a";
const SPEND_SECRET: &str = "2caefe4f2c6f96f779fd8ea2a93ab2f228234cddc4fe9cb75527bcd4ce0c8a03";
const VIEW_PUBLIC: &str = "2347d43b44e4c1d538a9cadb1edcde52dd66d48264d44316a5d94c322ecaf8dc";
const ADDRESS_HASH: &str = "71be58642b5fed1930fb4d4d12aafdd34795b804b53412d73237a9076bcb4c17";
const CANCEL_AUTH: &str = "af0d3332345412f496ddc835a3a4ce3a5eb04c50f2c7c5f7c9b8659439ff6ee3";
const OUTPUTS_HASH: &str = "b729cf709ae9211108510ea561ef96f29a88f1414479a7e19ff8eed61e26cbb8";
const WITHDRAW_AUTH: &str = "577a6cb99d84345f5354a7cef777b2b6d356b3ba239fc83d5eafe6a0abe3c309";
const CANCEL_EXTRA: &str = "0fa0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebf543a524fd2f783d3efaee132d893a132dc107a5fb7a77cc65211d74a10ff020a2347d43b44e4c1d538a9cadb1edcde52dd66d48264d44316a5d94c322ecaf8dc000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f";
const WITHDRAW_EXTRA: &str = "fea0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebf543a524fd2f783d3efaee132d893a132dc107a5fb7a77cc65211d74a10ff020a2347d43b44e4c1d538a9cadb1edcde52dd66d48264d44316a5d94c322ecaf8dcb729cf709ae9211108510ea561ef96f29a88f1414479a7e19ff8eed61e26cbb8000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f";
const DEPOSIT_EXTRA: &str = "fb01b5b8f0fe2dd0a54cb3f243a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebf71be58642b5fed1930fb4d4d12aafdd34795b804b53412d73237a9076bcb4c17";

fn wallet_secret() -> [u8; 32] {
    std::array::from_fn(|i| if i < 31 { i as u8 + 1 } else { 0 })
}

fn order_id() -> [u8; 32] {
    std::array::from_fn(|i| 0xA0 ^ i as u8)
}

fn fixed_proof() -> [u8; 64] {
    std::array::from_fn(|i| i as u8)
}

fn hex32(s: &str) -> [u8; 32] {
    hex::decode(s).unwrap().try_into().unwrap()
}

#[test]
fn keys_hashes_and_extras_match_the_cpp() {
    let keys = derive_limit_order_keys(&wallet_secret(), &order_id());
    assert_eq!(hex::encode(keys.spend_public), SPEND_PUBLIC);
    assert_eq!(hex::encode(keys.spend_secret), SPEND_SECRET);
    assert_eq!(hex::encode(keys.view_public), VIEW_PUBLIC);
    assert_eq!(hex::encode(keys.address_hash), ADDRESS_HASH);
    assert!(is_own_limit_order(&wallet_secret(), &order_id(), &keys.address_hash));
    assert!(!is_own_limit_order(&wallet_secret(), &[1u8; 32], &keys.address_hash));

    assert_eq!(hex::encode(limit_cancel_auth_hash(&order_id(), &keys.address_hash)), CANCEL_AUTH);

    let outputs = vec![
        TxOutput {
            amount: 50_000_000_000,
            target: OutputTarget::Commitment(CommitmentOutputTarget {
                commit_key: [0x22; 32],
                term: HEAT_TERM,
            }),
        },
        TxOutput { amount: 80_000, target: OutputTarget::Key([0x11; 32]) },
    ];
    let outputs_hash = limit_withdraw_outputs_hash(&outputs);
    assert_eq!(hex::encode(outputs_hash), OUTPUTS_HASH);
    assert_eq!(
        hex::encode(limit_withdraw_auth_hash(&order_id(), &keys.address_hash, &outputs_hash)),
        WITHDRAW_AUTH
    );

    assert_eq!(hex::encode(limit_cancel_extra(&order_id(), &keys, &fixed_proof())), CANCEL_EXTRA);
    assert_eq!(
        hex::encode(limit_withdraw_extra(&order_id(), &keys, &outputs_hash, &fixed_proof())),
        WITHDRAW_EXTRA
    );
    let mut deposit = Vec::new();
    add_limit_deposit_extra(
        &mut deposit,
        1,
        12_345_678_901,
        1_250_000,
        1_112_371,
        &order_id(),
        &hex32(ADDRESS_HASH),
    );
    assert_eq!(hex::encode(deposit), DEPOSIT_EXTRA);
}

fn fee_input() -> SpendableOutput {
    let secret = hash_to_scalar(b"fee input");
    let output_key = secret_key_to_public_key(&secret);
    SpendableOutput {
        amount: COIN,
        output_key,
        secret_key: secret,
        key_image: fuego_crypto::ring::generate_key_image(&output_key, &secret),
        global_index: 9,
        tx_hash: [1; 32],
        output_position: 0,
    }
}

fn built(spend: impl FnOnce(&OrderSpend, &mut StdRng) -> BuiltTransaction) -> BuiltTransaction {
    let view_secret = hash_to_scalar(b"view");
    let decoys = vec![vec![DecoyEntry {
        global_index: 1,
        out_key: secret_key_to_public_key(&hash_to_scalar(b"decoy")),
    }]];
    spend(
        &OrderSpend {
            order_id: &order_id(),
            wallet_spend_secret: &wallet_secret(),
            wallet_spend_public: &secret_key_to_public_key(&wallet_secret()),
            wallet_view_public: &secret_key_to_public_key(&view_secret),
            wallet_view_secret: &ViewSecretKey::new(view_secret),
            fee_inputs: &[fee_input()],
            fee_decoys: &decoys,
            fee: MINIMUM_FEE,
            largest_heat_note: LARGEST_HEAT_NOTE_AT_LAUNCH,
        },
        &mut StdRng::seed_from_u64(5),
    )
}

fn totals(tx: &BuiltTransaction) -> (u64, u64) {
    tx.tx.prefix.outputs.iter().fold((0, 0), |(xfg, heat), o| match o.target {
        OutputTarget::Key(_) => (xfg + o.amount, heat),
        OutputTarget::Commitment(_) => (xfg, heat + o.amount),
        OutputTarget::Unsupported(tag) => panic!("output tag {tag}"),
    })
}

fn assert_pays(tx: &BuiltTransaction, xfg_before_fee: u64, heat: u64) {
    let (xfg, heat_out) = totals(tx);
    let outputs = tx.tx.prefix.outputs.len();
    let fee = xfg_before_fee - xfg;
    let least = OutputRules::Notes.minimum_fee(outputs);
    let most = OutputRules::Notes.fee_to_reserve(outputs, MINIMUM_FEE);
    assert!((least..=most).contains(&fee), "{fee} for {outputs} outputs");
    assert_eq!(heat_out, heat);
}

#[test]
fn a_withdraw_declares_heat_no_note_can_carry() {
    let tx = built(|order, rng| order.withdraw(3 * COIN + 345, 7 * COIN + 34_567, rng).unwrap());

    assert_pays(&tx, 4 * COIN + 345, 7 * COIN);
    let field = order_field(&tx);
    assert_eq!(field.len(), 193 + 9);
    assert_eq!(field[193], TX_EXTRA_HEAT_DUST);
    assert_eq!(field[194..], 34_567u64.to_le_bytes());
}

/// The order field: between the tx public key and the janus base that ends
/// every extra spending XFG.
fn order_field(tx: &BuiltTransaction) -> &[u8] {
    let extra = &tx.tx.prefix.extra;
    let (field, janus_base) = extra[33..].split_at(extra.len() - 33 - 34);
    assert_eq!(janus_base[..2], [0x09, 1]);
    field
}

#[test]
fn withdraw_pays_escrow_and_proceeds_and_signs_those_outputs() {
    let tx = built(|order, rng| order.withdraw(3 * COIN, 7 * COIN, rng).unwrap());

    assert_pays(&tx, 4 * COIN, 7 * COIN);
    let field = order_field(&tx);
    let outputs_hash = limit_withdraw_outputs_hash(&tx.tx.prefix.outputs);
    assert_eq!(field[0], TX_EXTRA_LIMIT_WITHDRAW);
    assert_eq!(field[97..129], outputs_hash);
    assert!(check_signature(
        &limit_withdraw_auth_hash(&order_id(), &hex32(ADDRESS_HASH), &outputs_hash),
        &hex32(SPEND_PUBLIC),
        &field[129..193].try_into().unwrap(),
    ));
}

#[test]
fn cancel_moves_only_the_fee() {
    let tx = built(|order, rng| order.cancel(rng).unwrap());

    assert_pays(&tx, COIN, 0);
    let field = order_field(&tx);
    assert_eq!(field[0], TX_EXTRA_ORDER_CANCEL);
    assert!(check_signature(
        &limit_cancel_auth_hash(&order_id(), &hex32(ADDRESS_HASH)),
        &hex32(SPEND_PUBLIC),
        &field[97..].try_into().unwrap(),
    ));
}

#[test]
fn proceeds_must_cover_what_is_missing_from_the_escrow() {
    let sell = OrderDeposit { order_id: [0; 32], address_hash: [0; 32], side: 1, amount: 100 * COIN, target_price: COIN / 10 };
    // 40 XFG filled at 0.1 pays at least 3.96 HEAT, less per-fill rounding.
    let least = 396 * COIN / 100 - 10_800;
    assert!(sell.accounts_for(60 * COIN, least));
    assert!(!sell.accounts_for(60 * COIN, least - 1));
    assert!(sell.accounts_for(100 * COIN, 0));
    assert!(!sell.accounts_for(COIN, 4 * COIN));

    let buy = OrderDeposit { side: 0, amount: 10 * COIN, ..sell };
    // 4 HEAT spent at 0.1 buys at least 39.6 XFG.
    let least = 396 * COIN / 10 - 10_800;
    assert!(buy.accounts_for(6 * COIN, least));
    assert!(!buy.accounts_for(6 * COIN, least - 1));

    let unpriced = OrderDeposit { target_price: 0, side: 0, ..sell };
    assert!(!unpriced.accounts_for(COIN, u64::MAX));
}
