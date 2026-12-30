//! Gate G3: wire-format byte compatibility with the daemon's production
//! serializer (BinaryOutputStreamSerializer + CryptoNoteSerialization.cpp).
//! The golden hex below was produced by a C harness linked against the
//! daemon sources.

use fuego_sdk::serialization::{
    add_heat_dust_extra, parse_block_coinbase, parse_prefix, parse_query_blocks_lite_response, serialize_prefix,
    serialize_tx, tx_prefix_hash, CommitmentOutputTarget, CommitmentSpendInput, KeyInput, OutputTarget, Transaction,
    TransactionPrefix, TxInput, TxOutput, DEPOSIT_TERM_LP, HEAT_TERM,
};

fn key(start: u8) -> [u8; 32] {
    let mut k = [0u8; 32];
    for (i, b) in k.iter_mut().enumerate() {
        *b = start.wrapping_add(i as u8);
    }
    k
}

fn test_tx() -> Transaction {
    Transaction {
        prefix: TransactionPrefix {
            version: 1,
            unlock_time: 0,
            inputs: vec![
                TxInput::Key(KeyInput {
                    amount: 12345,
                    offsets: vec![17, 29, 1002, 1009],
                    key_image: key(0x01),
                }),
                TxInput::Key(KeyInput {
                    amount: 987654321,
                    offsets: vec![5],
                    key_image: key(0x21),
                }),
            ],
            outputs: vec![
                TxOutput { amount: 1_000_000, target: OutputTarget::Key(key(0x41)) },
                TxOutput { amount: 500_000, target: OutputTarget::Key(key(0x61)) },
            ],
            extra: {
                let mut e = vec![0x01u8];
                e.extend_from_slice(&key(0x81));
                e
            },
        },
        signatures: vec![
            {
                let mut sigs = Vec::new();
                for s in 0..4u8 {
                    let mut sig = [0u8; 64];
                    for i in 0..32 {
                        sig[i] = 0xa1u8.wrapping_add(s.wrapping_mul(3)).wrapping_add(i as u8);
                        sig[32 + i] = 0xc1u8.wrapping_add(s.wrapping_mul(3)).wrapping_add(i as u8);
                    }
                    sigs.push(sig);
                }
                sigs
            },
            {
                let mut sig = [0u8; 64];
                for i in 0..32 {
                    sig[i] = 0xe1u8.wrapping_add(i as u8);
                    sig[32 + i] = 0xf1u8.wrapping_add(i as u8);
                }
                vec![sig]
            },
        ],
    }
}

const GOLDEN_TX_HEX: &str = "01000202b96004110ccd07070102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f2002b1d1f9d60301052122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f4002c0843d024142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f60a0c21e026162636465666768696a6b6c6d6e6f707172737475767778797a7b7c7d7e7f8021018182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9fa0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0c1c2c3c4c5c6c7c8c9cacbcccdcecfd0d1d2d3d4d5d6d7d8d9dadbdcdddedfe0a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0c1c2c3c4c5c6c7c8c9cacbcccdcecfd0d1d2d3d4d5d6d7d8d9dadbdcdddedfe0e1e2e3a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0c1c2c3c4c5c6c7c8c9cacbcccdcecfd0d1d2d3d4d5d6d7d8d9dadbdcdddedfe0e1e2e3e4e5e6aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0c1c2c3c4c5c6c7c8c9cacbcccdcecfd0d1d2d3d4d5d6d7d8d9dadbdcdddedfe0e1e2e3e4e5e6e7e8e9e1e2e3e4e5e6e7e8e9eaebecedeeeff0f1f2f3f4f5f6f7f8f9fafbfcfdfeff00f1f2f3f4f5f6f7f8f9fafbfcfdfeff000102030405060708090a0b0c0d0e0f10";

const GOLDEN_FULL_HASH: &str = "e308dba0935b42298e323955d079abd040082feb662951c926057c9be7e3bf60";
const GOLDEN_PREFIX_HASH: &str = "394f0177824f2ae5407b86accd30fa2c1320e1c233bcff74aa4e64230db8b836";

#[test]
fn tx_serialization_matches_cpp() {
    let tx = test_tx();
    let bytes = serialize_tx(&tx);
    assert_eq!(hex::encode(&bytes), GOLDEN_TX_HEX, "tx bytes must match C++");
    let ph = tx_prefix_hash(&tx.prefix);
    assert_eq!(hex::encode(ph), GOLDEN_PREFIX_HASH, "prefix hash must match C++");
    let full = fuego_crypto::cn_fast_hash(&bytes);
    assert_eq!(hex::encode(full), GOLDEN_FULL_HASH, "full tx hash must match C++");
}

#[test]
fn prefix_parse_roundtrip() {
    let tx = test_tx();
    let bytes = serialize_prefix(&tx.prefix);
    let parsed = parse_prefix(&bytes).expect("parse_prefix");
    assert_eq!(parsed, tx.prefix);
}

#[test]
fn offsets_roundtrip() {
    use fuego_sdk::serialization::{absolute_offsets_to_relative, relative_offsets_to_absolute};
    let abs = vec![17u32, 29, 1002, 1009];
    let rel = absolute_offsets_to_relative(&abs);
    assert_eq!(rel, vec![17, 12, 973, 7]);
    let back = relative_offsets_to_absolute(&rel).unwrap();
    assert_eq!(back, abs);
}

/// Testnet blocks 1 and 5 as fuegod serialized them, and block 5 re-serialized by
/// suite with a parent of 5 transactions and a merge mining depth of 3.
const BLOCK_1: &str = concat!(
    "0100c8d2bbd9061614e9cacd5be7f14358a1abbb5f2b62a99f3aa025aca7acda1acb2fed1a44755cb6f37801",
    "0101ff0106b8070255a89988ca421fa1b444a48aced6943259c17b4e046ce873e4f39cf84b5641c3a01f0271",
    "2b586f2e937b9cef9e3f905431657270eb242a1581c009874933db69e20d06f0a20402ff3eee356fd2b0cc42",
    "84f81cd902b6bd5e77f3c8b4dfb9b0c814c1dcdf35cf6aa08d0602f2bebd4deb09125640ee17a01471a924d9",
    "fbcd3446c11ac20484f68262b64e4bc096b10202724f2407945584b122d9f4b494008d8f88a0e91e24236097",
    "2b15cbf3dd9e7c1c80c6868f0102c7201d3ca8116f777b65a4cbee3ea170eb217170cbb062a50a926f0567fd",
    "c2312101dfd3c2e260d063f53a615fa339b07d45b93e3fc1189ac354d8a85b296b56224000",
);
const BLOCK_5: &str = concat!(
    "040082ad57d9c60a52df14d7cc871602f702e75e36c386f06df8daf8f5d18ef7f8180100c9d2bbd906000000",
    "0000000000000000000000000000000000000000000000000000000000592945cd0100000000230321000d79",
    "ba31eb4254f66e569aa0b835f63e9af7a9f8222bed4662a59f6c83680974010501ff0505a80202f0f69d147a",
    "4a2a2cf3932ed4c9ab64b0b705e832fcf5868374db4e8f00d15b53f0a2040273b79bbc4fcf508f23fdbb3a09",
    "436b4386dc0a169a01a9f609977399c504842fa08d0602e0626a80c0e21d6e8f054c79ee65cf39b2faf8f22e",
    "13332916302cfa71e62893c096b10202bd168d946ecf2f080da0260fbf00680af9e55d20a99b36dae79beb4a",
    "3094362a80c6868f01027ab3ad5fc97afe9064c89d2e2402a2c9e2f54be8513433cea49cb475b6d5bd962101",
    "8e255f8d47a46d11e06335156d96cc18c64e032fb862e980f874d0b32ff656d900",
);
const BLOCK_5_MERGE_MINED: &str = concat!(
    "040082ad57d9c60a52df14d7cc871602f702e75e36c386f06df8daf8f5d18ef7f8180100c9d2bbd906000000",
    "0000000000000000000000000000000000000000000000000000000000592945cd0507000000000000000000",
    "0000000000000000000000000000000000000000000007000000000000000000000000000000000000000000",
    "0000000000000000000000000000500101000000000000000000000000000000000000000000000000000000",
    "00000000020a0303030303030303030303210305000000000000000000000000000000000000000000000000",
    "0000000000000009000000000000000000000000000000000000000000000000000000000000000900000000",
    "0000000000000000000000000000000000000000000000000000000900000000000000000000000000000000",
    "000000000000000000000000000000010501ff0505a80202f0f69d147a4a2a2cf3932ed4c9ab64b0b705e832",
    "fcf5868374db4e8f00d15b53f0a2040273b79bbc4fcf508f23fdbb3a09436b4386dc0a169a01a9f609977399",
    "c504842fa08d0602e0626a80c0e21d6e8f054c79ee65cf39b2faf8f22e13332916302cfa71e62893c096b102",
    "02bd168d946ecf2f080da0260fbf00680af9e55d20a99b36dae79beb4a3094362a80c6868f01027ab3ad5fc9",
    "7afe9064c89d2e2402a2c9e2f54be8513433cea49cb475b6d5bd9621018e255f8d47a46d11e06335156d96cc",
    "18c64e032fb862e980f874d0b32ff656d900",
);

#[test]
fn the_miner_transaction_of_a_block_matches_suite() {
    let block_1_coinbase = "3e717a27c9ecdfa10ee7d485353d79ac7024fa5d8dd33a03603f0128b32f6a3c";
    let block_5_coinbase = "5f932b7d621cea5dddd4bd4bc558d987749e7e86adf49ad9c86346dea0368cf1";
    for (block, tx_hash, outputs, unlock_time) in [
        (BLOCK_1, block_1_coinbase, 6, 1),
        (BLOCK_5, block_5_coinbase, 5, 5),
        (BLOCK_5_MERGE_MINED, block_5_coinbase, 5, 5),
    ] {
        let coinbase = parse_block_coinbase(&hex::decode(block).unwrap()).unwrap();
        assert_eq!(hex::encode(coinbase.tx_hash), tx_hash);
        assert_eq!(coinbase.prefix.outputs.len(), outputs);
        assert_eq!(coinbase.prefix.unlock_time, unlock_time);
    }
}

#[test]
fn a_malformed_block_is_an_error() {
    let block = hex::decode(BLOCK_5_MERGE_MINED).unwrap();
    let coinbase_end = block.len() - 1;
    for length in 0..coinbase_end {
        assert!(parse_block_coinbase(&block[..length]).is_err(), "cut at {length}");
    }
    for position in 0..block.len() {
        let mut corrupt = block.clone();
        corrupt[position] ^= 0xff;
        let _ = parse_block_coinbase(&corrupt);
    }
    let huge_output_count = [&[1, 0][..], &[0; 37], &[1, 0, 1, 0xff, 0], &[0xff; 9], &[1]].concat();
    assert!(parse_block_coinbase(&huge_output_count).is_err());
}

/// Printed by suite's own serializers: a KeyInput, a commitment spend, a HEAT
/// note, an LP note, an XFG output and 34,567 atoms of HEAT dust.
const NOTE_PREFIX: &str = "02000202b817020102aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa04a08d06020401bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb0003e0a71208011111111111111111111111111111111111111111111111111111111111111111ffffffff0f87ad4b08012222222222222222222222222222222222222222222222222222222222222222fdffffff0fe80702333333333333333333333333333333333333333333333333333333333333333309100787000000000000";
/// `/queryblockslite.bin` with that transaction, a swap refund input put before
/// its inputs and a limit order output before its outputs.
const NOTE_BLOCK_RESPONSE: &str = "01110101010102010114067374617475730a084f4b0b73746172744865696768740505000000000000000d63757272656e744865696768740509000000000000000a66756c6c4f6666736574050500000000000000056974656d738c040c07626c6f636b49640a80777777777777777777777777777777777777777777777777777777777777777705626c6f636b0a000a747850726566697865738c0408067478486173680a8088888888888888888888888888888888888888888888888888888888888888880874785072656669780c140776657273696f6e08020b756e6c6f636b5f74696d650500000000000000000376696e8c0c0804747970650a04090576616c75650c3c06616d6f756e7405a0860100000000000d66756e64696e675f74785f69640a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c0c6f75747075745f696e646578065c5c5c5c0b70617274795f615f6b65790a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c0b70617274795f625f6b65790a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c0d726566756e645f736368656d650a045c0a726566756e645f6b65790a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c0d726566756e645f686569676874065c5c5c5c0a6e6f74655f696e646578065c5c5c5c0762696e64696e670a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c076b5f696d6167650a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c0f70617274795f615f6b5f696d6167650a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c0f70617274795f625f6b5f696d6167650a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c0d70617274795f615f70726f6f660c08096368616c6c656e67650a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c08726573706f6e73650a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c0d70617274795f625f70726f6f660c08096368616c6c656e67650a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c08726573706f6e73650a805c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c0804747970650a04020576616c75650c0c06616d6f756e7405b80b0000000000000b6b65795f6f66667365747386080100000002000000076b5f696d6167650a80aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa0804747970650a04040576616c75650c1006616d6f756e7405a0860100000000000b6b65795f6f66667365747386080400000001000000076b5f696d6167650a80bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb10636c61696d65645f696e74657265737405000000000000000004766f75748c100806616d6f756e74050700000000000000067461726765740c0804747970650a040604646174610c14047369646508440570726963650544444444444444440a65787069726174696f6e0644444444097370656e645f6b65790a80444444444444444444444444444444444444444444444444444444444444444408766965775f6b65790a8044444444444444444444444444444444444444444444444444444444444444440806616d6f756e7405e093040000000000067461726765740c0804747970650a040804646174610c0c06736368656d650a0401036b65790a801111111111111111111111111111111111111111111111111111111111111111047465726d06ffffffff0806616d6f756e740587d6120000000000067461726765740c0804747970650a040804646174610c0c06736368656d650a0401036b65790a802222222222222222222222222222222222222222222222222222222222222222047465726d06fdffffff0806616d6f756e7405e803000000000000067461726765740c0804747970650a040204646174610c04036b65790a8033333333333333333333333333333333333333333333333333333333333333330565787472610a24100787000000000000";

fn note_prefix() -> TransactionPrefix {
    let commitment = |key, term| OutputTarget::Commitment(CommitmentOutputTarget { commit_key: [key; 32], term });
    let mut extra = Vec::new();
    add_heat_dust_extra(&mut extra, 34_567);
    TransactionPrefix {
        version: 2,
        unlock_time: 0,
        inputs: vec![
            TxInput::Key(KeyInput { amount: 3000, offsets: vec![1, 3], key_image: [0xaa; 32] }),
            TxInput::CommitmentSpend(CommitmentSpendInput {
                amount: 100_000,
                offsets: vec![4, 5],
                key_image: [0xbb; 32],
                claimed_interest: 0,
            }),
        ],
        outputs: vec![
            TxOutput { amount: 300_000, target: commitment(0x11, HEAT_TERM) },
            TxOutput { amount: 1_234_567, target: commitment(0x22, DEPOSIT_TERM_LP) },
            TxOutput { amount: 1000, target: OutputTarget::Key([0x33; 32]) },
        ],
        extra,
    }
}

#[test]
fn note_outputs_and_heat_dust_match_suite() {
    let bytes = serialize_prefix(&note_prefix());
    assert_eq!(hex::encode(&bytes), NOTE_PREFIX);
    assert_eq!(serialize_prefix(&parse_prefix(&bytes).unwrap()), bytes);

    let scheme_byte = NOTE_PREFIX.find("0801").unwrap() / 2 + 1;
    let mut unknown_scheme = bytes;
    unknown_scheme[scheme_byte] = 2;
    assert!(parse_prefix(&unknown_scheme).is_err());
}

#[test]
fn unsupported_inputs_and_outputs_keep_their_place_in_a_block() {
    let response = hex::decode(NOTE_BLOCK_RESPONSE).unwrap();
    let parsed = parse_query_blocks_lite_response(&response).unwrap();
    let prefix = &parsed.items[0].tx_prefixes[0].parsed;
    let expected = note_prefix();

    assert_eq!(prefix.inputs[0], TxInput::Unsupported(0x09));
    assert_eq!(prefix.outputs[0].target, OutputTarget::Unsupported(0x06));
    assert_eq!(prefix.outputs[1..], expected.outputs);
    assert_eq!(prefix.inputs.len(), 1 + expected.inputs.len());
    assert_eq!(prefix.extra, expected.extra);
}
