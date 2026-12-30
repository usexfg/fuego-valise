//! Output amounts and fees. From v11 every XFG and HEAT output is a note of a
//! fixed amount and the minimum fee grows with the output count (suite
//! `NoteDenominations.cpp`, `WalletOutputs.cpp`).

use std::collections::BTreeMap;

use crate::error::{Result, SdkError};
use crate::transaction_builder::{
    decompose_amount, takes_janus_base, DEFAULT_DUST_THRESHOLD, MAINNET_V11_HEIGHT, MINIMUM_FEE,
};

/// CryptoNoteConfig.h XFG_NOTE_DENOMINATIONS.
pub const XFG_NOTES: [u64; 15] = [
    10_000_000_000,
    3_000_000_000,
    1_000_000_000,
    300_000_000,
    100_000_000,
    30_000_000,
    10_000_000,
    3_000_000,
    1_000_000,
    300_000,
    100_000,
    30_000,
    10_000,
    3_000,
    1_000,
];
/// CryptoNoteConfig.h HEAT_NOTE_DENOMINATIONS.
pub const HEAT_NOTES: [u64; 10] = [
    3_000_000_000,
    1_000_000_000,
    300_000_000,
    100_000_000,
    30_000_000,
    10_000_000,
    3_000_000,
    1_000_000,
    300_000,
    100_000,
];
pub const SMALLEST_XFG_NOTE: u64 = XFG_NOTES[XFG_NOTES.len() - 1];
pub const SMALLEST_HEAT_NOTE: u64 = HEAT_NOTES[HEAT_NOTES.len() - 1];

/// HEAT starts with no outputs to hide among, so wallets begin with notes up to
/// 10 HEAT and open each larger one once enough of the previous exist.
pub const LARGEST_HEAT_NOTE_AT_LAUNCH: u64 = 100_000_000;
pub const OUTPUTS_BEFORE_NEXT_HEAT_NOTE: usize = 64;
/// Every mint adds at least this many notes to the pool others hide among.
pub const LEAST_NOTES_PER_MINT: usize = 16;

/// Notes of the largest open amount in one transaction before a larger one is used.
const MOST_CAPPED_HEAT_NOTES: u64 = 200;

/// CryptoNoteConfig.h MINIMUM_FEE_PER_OUTPUT.
const FEE_PER_OUTPUT: u64 = 1_000;
/// WalletOutputs.h kMaxNotesBelowTopNote: covers any change under 1,000 XFG.
const CHANGE_NOTES_TO_RESERVE_FOR: usize = 28;
/// WalletOutputs.h kMaxNotesPerSplit.
const MAX_NOTES_PER_SPLIT: u64 = 100_000;
/// Two mempool lifetimes: a transaction built this close to the fork may still
/// be waiting when v11 rules start.
const MAINNET_BLOCKS_BEFORE_V11: u64 = 180;

/// How ordinary XFG outputs are shaped at a height.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutputRules {
    /// Decimal digits and a flat fee.
    Digits,
    /// Notes and a fee per output.
    Notes,
}

/// What a plain XFG transaction entering the block at `next_height` must follow.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SendRules {
    pub outputs: OutputRules,
    pub janus_base: bool,
}

impl SendRules {
    pub fn at(next_height: u64, testnet: bool) -> Self {
        let notes = testnet || next_height.saturating_add(MAINNET_BLOCKS_BEFORE_V11) > MAINNET_V11_HEIGHT;
        Self {
            outputs: if notes { OutputRules::Notes } else { OutputRules::Digits },
            janus_base: takes_janus_base(next_height, testnet),
        }
    }
}

impl OutputRules {
    pub fn minimum_fee(self, outputs: usize) -> u64 {
        match self {
            Self::Digits => MINIMUM_FEE,
            Self::Notes => MINIMUM_FEE.max(FEE_PER_OUTPUT.saturating_mul(outputs as u64)),
        }
    }

    /// The fee to select inputs for, so that change under 1,000 XFG always
    /// settles inside it.
    pub fn fee_to_reserve(self, other_outputs: usize, requested: u64) -> u64 {
        match self {
            Self::Digits => requested.max(MINIMUM_FEE),
            Self::Notes => requested.max(self.minimum_fee(other_outputs + CHANGE_NOTES_TO_RESERVE_FOR)),
        }
    }

    /// Outputs up to this amount are left alone: too small to have decoys.
    pub fn dust_threshold(self) -> u64 {
        match self {
            Self::Digits => DEFAULT_DUST_THRESHOLD,
            Self::Notes => SMALLEST_XFG_NOTE - 1,
        }
    }

    /// Output amounts paying exactly `amount`.
    pub fn payment(self, amount: u64) -> Result<Vec<u64>> {
        match self {
            Self::Digits => Ok(digits(amount)),
            Self::Notes => match split(amount, &XFG_NOTES)? {
                (notes, 0) => Ok(notes),
                _ => Err(SdkError::Serialization(
                    "XFG is paid in steps of 0.0001 XFG".into(),
                )),
            },
        }
    }

    /// Change and fee for a transaction whose inputs leave `available` XFG
    /// beyond what it pays out in `other_outputs` outputs. What no note can
    /// carry goes to the fee.
    pub fn settle_change(self, available: u64, other_outputs: usize, requested_fee: u64) -> Result<XfgChange> {
        let mut fee = requested_fee.max(self.minimum_fee(other_outputs));
        loop {
            let change = available
                .checked_sub(fee)
                .ok_or(SdkError::InsufficientFunds { need: fee, have: available })?;
            let (amounts, unpaid) = match self {
                Self::Digits => (digits(change), 0),
                Self::Notes => split(change, &XFG_NOTES)?,
            };
            let least = self.minimum_fee(other_outputs + amounts.len());
            if fee + unpaid >= least {
                return Ok(XfgChange { amounts, fee: fee + unpaid });
            }
            fee = least;
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XfgChange {
    pub amounts: Vec<u64>,
    /// The whole XFG fee: at least the minimum, plus what no note can carry.
    pub fee: u64,
}

fn digits(amount: u64) -> Vec<u64> {
    let (mut chunks, dust) = decompose_amount(amount, DEFAULT_DUST_THRESHOLD);
    chunks.extend((dust > 0).then_some(dust));
    chunks
}

/// Fewest notes first, and the part below the smallest note.
fn split(amount: u64, denominations: &[u64]) -> Result<(Vec<u64>, u64)> {
    let mut counts = Vec::with_capacity(denominations.len());
    let mut rest = amount;
    for note in denominations {
        counts.push(rest / note);
        rest %= note;
    }
    let total = counts.iter().fold(0u64, |sum, count| sum.saturating_add(*count));
    if total > MAX_NOTES_PER_SPLIT {
        return Err(SdkError::Serialization(format!(
            "amount {amount} would split into more than {MAX_NOTES_PER_SPLIT} outputs"
        )));
    }
    let notes = denominations
        .iter()
        .zip(counts)
        .flat_map(|(note, count)| std::iter::repeat_n(*note, count as usize))
        .collect();
    Ok((notes, rest))
}

/// `amount` HEAT in notes no larger than `largest`, and what no note can carry.
/// Larger notes are used where the transaction would otherwise have too many outputs.
pub fn split_heat(amount: u64, largest: u64) -> Result<(Vec<u64>, u64)> {
    let mut top = largest;
    while amount / top > MOST_CAPPED_HEAT_NOTES {
        let Some(larger) = next_larger_heat_note(top) else { break };
        top = larger;
    }
    let opened = HEAT_NOTES.iter().position(|note| *note <= top).unwrap_or(HEAT_NOTES.len());
    split(amount, &HEAT_NOTES[opened..])
}

/// `amount` HEAT in notes no larger than `largest`, refused when some is left over.
pub fn exact_heat_notes(amount: u64, largest: u64) -> Result<Vec<u64>> {
    match split_heat(amount, largest)? {
        (notes, 0) => Ok(notes),
        _ => Err(SdkError::Serialization("HEAT moves in steps of 0.01 HEAT".into())),
    }
}

pub fn next_larger_heat_note(note: u64) -> Option<u64> {
    HEAT_NOTES.iter().rev().copied().find(|larger| *larger > note)
}

/// Notes for a mint: at least [`LEAST_NOTES_PER_MINT`] where the amount allows,
/// breaking up notes into the amounts the chain has fewest of.
pub fn split_mint(amount: u64, largest: u64, outputs_on_chain: &BTreeMap<u64, usize>) -> Result<Vec<u64>> {
    let mut notes = exact_heat_notes(amount, largest)?;
    while notes.len() < LEAST_NOTES_PER_MINT {
        let supply_below = |note: u64| {
            let smaller = next_smaller_heat_note(note);
            let minted_here = notes.iter().filter(|n| Some(**n) == smaller).count();
            smaller.map(|n| outputs_on_chain.get(&n).copied().unwrap_or(0) + minted_here)
        };
        let to_break = notes
            .iter()
            .enumerate()
            .filter_map(|(position, note)| Some((supply_below(*note)?, position)))
            .min();
        let Some((_, position)) = to_break else { break };
        let note = notes.swap_remove(position);
        let smaller = next_smaller_heat_note(note).unwrap_or(SMALLEST_HEAT_NOTE);
        notes.extend(exact_heat_notes(note, smaller)?);
    }
    notes.sort_unstable_by(|a, b| b.cmp(a));
    Ok(notes)
}

fn next_smaller_heat_note(note: u64) -> Option<u64> {
    HEAT_NOTES.iter().copied().find(|smaller| *smaller < note)
}

/// The amount to declare for a payout capped at `current`: whole notes, near
/// `wanted`, never under `floor`.
pub fn payable_payout(wanted: u64, floor: u64, current: u64, smallest_note: u64) -> Option<u64> {
    let below = wanted - wanted % smallest_note;
    if below >= floor && below > 0 {
        return Some(below);
    }
    below.checked_add(smallest_note).filter(|above| *above >= floor && *above <= current)
}

/// Expected values from suite `tests/UnitTests/WalletOutputsTest.cpp`.
#[cfg(test)]
mod tests {
    use super::*;
    use rand::{rngs::StdRng, Rng, SeedableRng};

    const COIN: u64 = 10_000_000;

    fn sum(amounts: &[u64]) -> u64 {
        amounts.iter().sum()
    }

    #[test]
    fn note_rules_start_two_pool_lifetimes_before_the_fork() {
        let outputs_at = |height, testnet| SendRules::at(height, testnet).outputs;
        assert_eq!(outputs_at(MAINNET_V11_HEIGHT - 180, false), OutputRules::Digits);
        assert_eq!(outputs_at(MAINNET_V11_HEIGHT - 179, false), OutputRules::Notes);
        assert_eq!(outputs_at(u64::MAX, false), OutputRules::Notes);
        assert_eq!(outputs_at(1, true), OutputRules::Notes);
    }

    #[test]
    fn the_smallest_note_is_selectable_only_under_note_rules() {
        assert_eq!(OutputRules::Digits.dust_threshold(), 1000);
        assert_eq!(OutputRules::Notes.dust_threshold(), 999);
    }

    #[test]
    fn digits_keep_the_whole_amount_and_the_flat_fee() {
        assert_eq!(sum(&OutputRules::Digits.payment(2 * COIN + 12345).unwrap()), 2 * COIN + 12345);
        let change = OutputRules::Digits.settle_change(3 * COIN, 40, MINIMUM_FEE).unwrap();
        assert_eq!(change.fee, MINIMUM_FEE);
        assert_eq!(sum(&change.amounts), 3 * COIN - MINIMUM_FEE);
    }

    #[test]
    fn notes_leave_what_none_can_carry() {
        let (notes, unpaid) = split(2 * COIN + 12345, &XFG_NOTES).unwrap();
        assert_eq!((sum(&notes), unpaid), (2 * COIN + 12000, 345));
        assert!(notes.iter().all(|note| XFG_NOTES.contains(note)));

        let (notes, unpaid) = split_heat(7 * COIN + 1_234_567, HEAT_NOTES[0]).unwrap();
        assert_eq!((sum(&notes), unpaid), (7 * COIN + 1_200_000, 34_567));
        assert!(notes.iter().all(|note| HEAT_NOTES.contains(note)));

        assert!(OutputRules::Notes.payment(COIN + 1).is_err());
        assert!(OutputRules::Digits.payment(COIN + 1).is_ok());
        assert!(exact_heat_notes(COIN + 1, HEAT_NOTES[0]).is_err());
    }

    #[test]
    fn change_and_fee_settle_together() {
        let mut rng = StdRng::seed_from_u64(20261208);
        for _ in 0..20_000 {
            let other_outputs = rng.gen_range(0..40);
            let requested = rng.gen_range(0..3) * MINIMUM_FEE;
            let wanted = rng.gen_range(0..5000 * COIN);
            let available = wanted + OutputRules::Notes.fee_to_reserve(other_outputs, requested);
            let change = OutputRules::Notes.settle_change(available, other_outputs, requested).unwrap();
            assert_eq!(available, sum(&change.amounts) + change.fee);
            assert!(change.fee >= requested);
            assert!(change.fee >= OutputRules::Notes.minimum_fee(other_outputs + change.amounts.len()));
            assert!(change.amounts.iter().all(|note| XFG_NOTES.contains(note)));
        }
    }

    #[test]
    fn the_fee_reserve_covers_the_worst_change() {
        let worst = 9_999_999_000;
        assert_eq!(OutputRules::Notes.payment(worst).unwrap().len(), 21);
        for other_outputs in [0usize, 1, 10] {
            let reserve = OutputRules::Notes.fee_to_reserve(other_outputs, MINIMUM_FEE);
            for steps in 0..=80 {
                let wanted = worst - reserve + 1000 * (other_outputs as u64 + 21 + steps) - 40_000;
                let change = OutputRules::Notes
                    .settle_change(wanted + reserve, other_outputs, MINIMUM_FEE)
                    .unwrap();
                assert!(change.fee <= reserve && sum(&change.amounts) >= wanted);
            }
        }
    }

    #[test]
    fn change_that_cannot_pay_the_minimum_fee_is_refused() {
        let least = OutputRules::Notes.minimum_fee(20);
        assert!(OutputRules::Notes.settle_change(least - 1, 20, 0).is_err());
        let change = OutputRules::Notes.settle_change(least, 20, 0).unwrap();
        assert_eq!(change, XfgChange { amounts: vec![], fee: least });
    }

    #[test]
    fn a_split_into_too_many_notes_is_refused_not_allocated() {
        assert!(OutputRules::Notes.settle_change(u64::MAX, 0, 0).is_err());
        assert!(split_heat(u64::MAX, HEAT_NOTES[0]).is_err());
        assert!(split(MAX_NOTES_PER_SPLIT * XFG_NOTES[0], &XFG_NOTES).is_ok());
        assert!(split(MAX_NOTES_PER_SPLIT * XFG_NOTES[0] + SMALLEST_XFG_NOTE, &XFG_NOTES).is_err());
    }

    #[test]
    fn heat_notes_stop_at_the_largest_open_one() {
        let notes = exact_heat_notes(301 * COIN, LARGEST_HEAT_NOTE_AT_LAUNCH).unwrap();
        assert_eq!(sum(&notes), 301 * COIN);
        assert_eq!(notes[0], LARGEST_HEAT_NOTE_AT_LAUNCH);
        assert_eq!(exact_heat_notes(2_000 * COIN, LARGEST_HEAT_NOTE_AT_LAUNCH).unwrap().len(), 200);
        let too_many_for_the_cap = exact_heat_notes(2_010 * COIN, LARGEST_HEAT_NOTE_AT_LAUNCH).unwrap();
        assert_eq!((sum(&too_many_for_the_cap), too_many_for_the_cap[0]), (2_010 * COIN, 300_000_000));
        assert_eq!(next_larger_heat_note(LARGEST_HEAT_NOTE_AT_LAUNCH), Some(300_000_000));
        assert_eq!(next_larger_heat_note(HEAT_NOTES[0]), None);
    }

    #[test]
    fn a_mint_makes_sixteen_notes_and_prefers_the_scarce_ones() {
        let empty = BTreeMap::new();
        for amount in [COIN, 10 * COIN, 123_400_000, 1000 * COIN] {
            let notes = split_mint(amount, LARGEST_HEAT_NOTE_AT_LAUNCH, &empty).unwrap();
            assert_eq!(sum(&notes), amount);
            assert!(notes.len() >= LEAST_NOTES_PER_MINT, "{amount} gave {}", notes.len());
            assert!(notes.iter().all(|n| HEAT_NOTES.contains(n) && *n <= LARGEST_HEAT_NOTE_AT_LAUNCH));
        }
        let smallest_mint = split_mint(1_000_000, LARGEST_HEAT_NOTE_AT_LAUNCH, &empty).unwrap();
        assert_eq!(smallest_mint, [SMALLEST_HEAT_NOTE; 10]);

        let plenty_of_small: BTreeMap<u64, usize> =
            HEAT_NOTES.iter().map(|n| (*n, if *n < 10_000_000 { 1000 } else { 0 })).collect();
        let notes = split_mint(100 * COIN, LARGEST_HEAT_NOTE_AT_LAUNCH, &plenty_of_small).unwrap();
        assert!(notes.iter().all(|n| *n >= 10_000_000), "{notes:?}");
    }

    #[test]
    fn a_payout_is_whole_notes_between_the_floor_and_the_maximum() {
        assert_eq!(payable_payout(1_234_567, 1_100_000, 1_300_000, SMALLEST_HEAT_NOTE), Some(1_200_000));
        assert_eq!(payable_payout(1_234_567, 1_210_000, 1_300_000, SMALLEST_HEAT_NOTE), Some(1_300_000));
        assert_eq!(payable_payout(1_234_567, 1_210_000, 1_299_999, SMALLEST_HEAT_NOTE), None);
        assert_eq!(payable_payout(99_999, 0, 99_999, SMALLEST_HEAT_NOTE), None);
        assert_eq!(payable_payout(0, 0, 0, SMALLEST_XFG_NOTE), None);
    }
}
