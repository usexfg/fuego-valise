//! Which HEAT notes this wallet makes. A note hides only among notes of its own
//! amount, so larger ones wait until the chain holds enough of the next size down.

use std::collections::BTreeMap;

use fuego_sdk::notes::{
    next_larger_heat_note, split_mint, HEAT_NOTES, LARGEST_HEAT_NOTE_AT_LAUNCH, OUTPUTS_BEFORE_NEXT_HEAT_NOTE,
    SMALLEST_HEAT_NOTE,
};
use fuego_sdk::serialization::HEAT_TERM;

use super::WalletService;

pub(super) fn ensure_heat_is_payable(amount: u64) -> Result<(), String> {
    if amount % SMALLEST_HEAT_NOTE != 0 {
        return Err("HEAT moves in steps of 0.01 HEAT".into());
    }
    Ok(())
}

impl WalletService {
    /// Spendable HEAT notes of this amount on the chain, counted no further than
    /// opening the next larger note needs.
    async fn heat_notes_on_chain(&self, note: u64) -> Result<usize, String> {
        let wanted = OUTPUTS_BEFORE_NEXT_HEAT_NOTE as u64;
        Ok(self.daemon.get_random_commitment_outs(note, wanted, 0, HEAT_TERM).await?.len())
    }

    pub(super) async fn largest_open_heat_note(&self) -> Result<u64, String> {
        let mut largest = LARGEST_HEAT_NOTE_AT_LAUNCH;
        while let Some(larger) = next_larger_heat_note(largest) {
            if self.heat_notes_on_chain(largest).await? < OUTPUTS_BEFORE_NEXT_HEAT_NOTE {
                break;
            }
            largest = larger;
        }
        Ok(largest)
    }

    pub(super) async fn mint_notes(&self, heat: u64) -> Result<Vec<u64>, String> {
        let largest = self.largest_open_heat_note().await?;
        let mut on_chain = BTreeMap::new();
        for note in HEAT_NOTES.into_iter().filter(|note| *note < largest) {
            on_chain.insert(note, self.heat_notes_on_chain(note).await?);
        }
        split_mint(heat, largest, &on_chain).map_err(|e| e.to_string())
    }
}
