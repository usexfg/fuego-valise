//! End-to-end builder test: a complete transaction (selection, decoys,
//! output derivation, signing, serialization) built with a deterministic
//! RNG. The produced per-input ring artifacts were verified by the C++
//! daemon's check_ring_signature via the cross-language harness; the test
//! pins the tx hash so CI catches any drift.

use fuego_crypto::ref10::{ge_p3_tobytes, ge_scalarmult_base, random_scalar, GeP3};
use fuego_crypto::ring::{hash_to_scalar, secret_key_to_public_key};
use fuego_sdk::serialization::{parse_extra_pubkey, serialize_inputs, serialize_tx, TxInput};
use fuego_sdk::transaction_builder::{
    build_transaction, recover_tx_secret, select_inputs, BuildDestination, DecoyEntry, SpendableOutput, ViewSecretKey,
    DEFAULT_DUST_THRESHOLD, MINIMUM_FEE,
};
use rand::rngs::StdRng;
use rand::SeedableRng;

fn make_output(
    amount: u64,
    secret: [u8; 32],
    global_index: u32,
    output_position: u32,
) -> SpendableOutput {
    let mut p = GeP3::default();
    ge_scalarmult_base(&mut p, &secret);
    let mut output_key = [0u8; 32];
    ge_p3_tobytes(&mut output_key, &p);
    let key_image = fuego_crypto::generate_key_image(&fuego_crypto::PublicKey(output_key), &secret);
    SpendableOutput {
        amount,
        output_key,
        secret_key: secret,
        key_image: key_image.0,
        global_index,
        tx_hash: [0x11; 32],
        output_position,
    }
}

fn make_decoy(global_index: u32, tag: u8) -> DecoyEntry {
    // decoy pubkeys: valid curve points via scalarmult_base of a fixed scalar
    let secret = {
        let mut s = [0u8; 32];
        s[0] = tag;
        s[31] = 7;
        s
    };
    let mut p = GeP3::default();
    ge_scalarmult_base(&mut p, &secret);
    let mut out_key = [0u8; 32];
    ge_p3_tobytes(&mut out_key, &p);
    DecoyEntry {
        global_index,
        out_key,
    }
}

fn tx_public_key_seeded_with(seed: &[u8; 32], inputs: &[TxInput]) -> [u8; 32] {
    let mut preimage = seed.to_vec();
    preimage.extend_from_slice(&fuego_crypto::cn_fast_hash(&serialize_inputs(inputs)));
    secret_key_to_public_key(&hash_to_scalar(&preimage))
}

#[test]
fn the_key_of_a_sent_transaction_is_recovered_under_either_seed() {
    let view_secret = hash_to_scalar(b"view");
    let view_public = secret_key_to_public_key(&view_secret);
    let own = ViewSecretKey::new(view_secret);
    let input = make_output(5_000_000, hash_to_scalar(b"input"), 7, 0);
    let dest = BuildDestination {
        amount: 5_000_000 - MINIMUM_FEE,
        spend_pub: secret_key_to_public_key(&hash_to_scalar(b"to")),
        view_pub: view_public,
    };
    let recovered_public_key = |seed: [u8; 32]| {
        let tx = build_transaction(
            &[input.clone()],
            &[dest.clone()],
            &ViewSecretKey::new(seed),
            MINIMUM_FEE,
            0,
            &[Vec::new()],
            0,
            false,
            &mut StdRng::seed_from_u64(1),
        )
        .unwrap();
        let carried = parse_extra_pubkey(&tx.tx.prefix.extra).unwrap();
        recover_tx_secret(&tx.tx.prefix, &own).map(|(secret, public)| {
            assert_eq!(public, carried);
            assert_eq!(secret_key_to_public_key(&secret), carried);
        })
    };
    assert!(recovered_public_key(view_secret).is_some());
    assert!(recovered_public_key(view_public).is_some(), "sent before the seed was fixed");
    assert!(recovered_public_key([9; 32]).is_none(), "another wallet's transaction");
}

#[test]
fn full_transaction_build() {
    let mut rng = StdRng::seed_from_u64(0xBEEF_CAFE_1234_5678);

    // Wallet keys (arbitrary but fixed).
    let spend_secret = {
        let mut s = [0u8; 32];
        s[0] = 1;
        s
    };
    let view_secret = {
        let mut s = [0u8; 32];
        s[0] = 2;
        s
    };
    let mut spend_pub_p = GeP3::default();
    ge_scalarmult_base(&mut spend_pub_p, &spend_secret);
    let mut spend_pub = [0u8; 32];
    ge_p3_tobytes(&mut spend_pub, &spend_pub_p);
    let mut view_pub_p = GeP3::default();
    ge_scalarmult_base(&mut view_pub_p, &view_secret);
    let mut view_pub = [0u8; 32];
    ge_p3_tobytes(&mut view_pub, &view_pub_p);

    // Available outputs: 10, 200, 5000, 20000, 5000000.
    let available: Vec<SpendableOutput> = vec![
        make_output(10, random_scalar(&mut rng), 100, 0),
        make_output(200, random_scalar(&mut rng), 101, 0),
        make_output(5000, random_scalar(&mut rng), 102, 0),
        make_output(20000, random_scalar(&mut rng), 103, 0),
        make_output(5_000_000, random_scalar(&mut rng), 104, 0),
    ];

    let amount = 1_000_000;
    let fee = MINIMUM_FEE;
    let (selected, found) = select_inputs(&available, amount + fee, DEFAULT_DUST_THRESHOLD, &mut rng);
    assert!(found >= amount + fee, "selection must cover amount+fee");

    // Recipient keys.
    let recv_secret = {
        let mut s = [0u8; 32];
        s[0] = 3;
        s
    };
    let mut recv_p = GeP3::default();
    ge_scalarmult_base(&mut recv_p, &recv_secret);
    let mut recv_spend = [0u8; 32];
    ge_p3_tobytes(&mut recv_spend, &recv_p);
    let recv_view = view_pub; // same view key for the recipient in this test

    let change = found - amount - fee;
    let (change_chunks, dust) = fuego_sdk::transaction_builder::decompose_change(
        change,
        DEFAULT_DUST_THRESHOLD,
    );

    let mut dests = vec![BuildDestination {
        amount,
        spend_pub: recv_spend,
        view_pub: recv_view,
    }];
    for chunk in change_chunks {
        dests.push(BuildDestination {
            amount: chunk,
            spend_pub,
            view_pub,
        });
    }
    if dust > 0 {
        dests.push(BuildDestination {
            amount: dust,
            spend_pub,
            view_pub,
        });
    }

    // Decoys: 4 per input, global indices around the real one.
    let mixin = 4;
    let mut decoys = Vec::new();
    for input in &selected {
        let mut group = Vec::new();
        for k in 0..mixin {
            let idx = input.global_index + 1 + k as u32;
            group.push(make_decoy(idx, (input.global_index % 250) as u8 + k as u8));
        }
        decoys.push(group);
    }

    let built = build_transaction(&selected, &dests, &ViewSecretKey::new(view_secret), fee, mixin, &decoys, 0, false, &mut rng)
        .expect("build_transaction");

    // Structural invariants.
    assert_eq!(built.tx.prefix.version, 1);
    assert_eq!(built.tx.prefix.inputs.len(), selected.len());
    let out_sum: u64 = built.tx.prefix.outputs.iter().map(|o| o.amount).sum();
    let in_sum: u64 = built.tx.prefix.inputs.iter().map(|i| i.amount()).sum();
    assert_eq!(in_sum - out_sum, fee);
    assert_eq!(built.serialized, serialize_tx(&built.tx));
    assert_eq!(
        built.tx_hash,
        fuego_crypto::cn_fast_hash(&built.serialized)
    );

    let carried_key = parse_extra_pubkey(&built.tx.prefix.extra).unwrap();
    assert_ne!(tx_public_key_seeded_with(&view_pub, &built.tx.prefix.inputs), carried_key);
    assert_eq!(tx_public_key_seeded_with(&view_secret, &built.tx.prefix.inputs), carried_key);

    // The tx hash and every ring signature of this exact transaction were
    // verified against the C++ daemon verification path via the
    // cross-language harness (parse + check_ring_signature). Pin the hash.
    assert_eq!(
        hex::encode(built.tx_hash),
        "d8dee9c29622066025ffa15bfa2f738d93ad7a166ad948a2e1a72826f40f0e96"
    );

    println!("TXHEX {}", hex::encode(&built.serialized));

    // Print the per-input ring artifacts for the C++ harness.
    for (i, input) in built.tx.prefix.inputs.iter().enumerate() {
        let (offsets, image) = match input {
            fuego_sdk::serialization::TxInput::Key(k) => (&k.offsets, &k.key_image),
            fuego_sdk::serialization::TxInput::CommitmentSpend(c) => (&c.offsets, &c.key_image),
        };
        // reconstruct the ring order used at signing time: decoys + real sorted by index
        let mut ring: Vec<(u32, [u8; 32])> = decoys[i]
            .iter()
            .map(|d| (d.global_index, d.out_key))
            .collect();
        ring.push((offsets[0], selected[i].output_key));
        ring.sort_by_key(|(idx, _)| *idx);
        println!("RING {} {} {}", i, hex::encode(built.prefix_hash), hex::encode(image));
        for (idx, key) in ring {
            println!("  {} {}", idx, hex::encode(key));
        }
        let flat: Vec<u8> = built.tx.signatures[i].iter().flatten().cloned().collect();
        println!("SIG {} {}", i, hex::encode(flat));
    }
}
