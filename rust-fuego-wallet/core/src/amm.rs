//! fuego-suite `AmmPool.cpp`, and the swap rules `Blockchain.cpp` checks.

const COIN: u64 = 10_000_000;
const FEE_DIVISOR: u64 = 10_000;
/// CryptoNoteConfig.h HEARTH_FEE_BPS.
const HEARTH_FEE_BPS: u64 = 100;
/// CryptoNoteConfig.h HEARTH_MAX_BLOCK_PRICE_MOVE_PCT.
const HEARTH_MAX_BLOCK_PRICE_MOVE_PCT: u128 = 100;

pub fn amm_output_amount(input: u64, reserve_in: u64, reserve_out: u64, fee_bps: u64) -> u64 {
    if reserve_in == 0 || reserve_out == 0 || input == 0 {
        return 0;
    }
    let fee_adjusted = (FEE_DIVISOR - fee_bps) as u128;
    let numerator = (reserve_out as u128 * input as u128).checked_mul(fee_adjusted);
    let denominator =
        reserve_in as u128 * FEE_DIVISOR as u128 + input as u128 * fee_adjusted;
    numerator.map_or(0, |n| (n / denominator) as u64)
}

/// The most a swap may declare as output: the curve output less the taker fee.
pub fn amm_swap_net_output(input: u64, reserve_in: u64, reserve_out: u64) -> u64 {
    let gross = amm_output_amount(input, reserve_in, reserve_out, 0);
    (gross as u128 * (FEE_DIVISOR - HEARTH_FEE_BPS) as u128 / FEE_DIVISOR as u128) as u64
}

pub fn amm_spot_price(reserve_a: u64, reserve_b: u64) -> u64 {
    if reserve_a == 0 {
        return 0;
    }
    (reserve_b as u128 * COIN as u128 / reserve_a as u128) as u64
}

/// Whether the swap moves the pool past the per-block price band. Counts the
/// whole taker fee as leaving the output reserve; consensus removes only the
/// CD share of it, so this never passes a swap consensus would refuse.
pub fn swap_exceeds_price_band(
    sells_xfg: bool,
    input: u64,
    output: u64,
    reserve_xfg: u64,
    reserve_heat: u64,
) -> bool {
    let opening = amm_spot_price(reserve_xfg, reserve_heat) as u128;
    let (reserve_in, reserve_out) = if sells_xfg {
        (reserve_xfg, reserve_heat)
    } else {
        (reserve_heat, reserve_xfg)
    };
    let whole_fee = (output as u128 * HEARTH_FEE_BPS as u128
        / (FEE_DIVISOR - HEARTH_FEE_BPS) as u128) as u64;
    let after_in = reserve_in.checked_add(input);
    let after_out = reserve_out
        .checked_sub(output)
        .and_then(|left| left.checked_sub(whole_fee));
    let (Some(after_in), Some(after_out)) = (after_in, after_out) else {
        return true;
    };
    let after = if sells_xfg {
        amm_spot_price(after_in, after_out)
    } else {
        amm_spot_price(after_out, after_in)
    } as u128;
    let band = 100 + HEARTH_MAX_BLOCK_PRICE_MOVE_PCT;
    after * 100 > opening * band || after * band < opening * 100
}

#[cfg(test)]
mod tests {
    use super::*;

    /// (input, reserve_in, reserve_out, out@0bps, out@100bps, net, spot),
    /// printed by the suite's AmmPool.cpp compiled from the pinned submodule.
    const CPP_VECTORS: [(u64, u64, u64, u64, u64, u64, u64); 10] = [
        (10000000, 8000000000000, 1000000000000, 1249998, 1237498, 1237498, 1250000),
        (1, 8000000000000, 1000000000000, 0, 0, 0, 1250000),
        (7, 10, 1000, 411, 409, 406, 1000000000),
        (123456789, 80000000000, 10000000000, 15408320, 15254472, 15254236, 1250000),
        (10000000000, 10000000000, 80000000000, 40000000000, 39798994974, 39600000000, 80000000),
        (4999999999999, 8000000000001, 999999999999, 384615384614, 382239382238, 380769230767, 1249999),
        (80000000000000, 80000000000000, 80000000000000, 40000000000000, 39798994974874, 39600000000000, 10000000),
        (1000000, 1, 1, 0, 0, 0, 10000000),
        (5, 0, 100, 0, 0, 0, 0),
        (0, 100, 100, 0, 0, 0, 10000000),
    ];

    #[test]
    fn matches_the_cpp_pool_math() {
        for (input, reserve_in, reserve_out, gross, curve_fee, net, spot) in CPP_VECTORS {
            assert_eq!(amm_output_amount(input, reserve_in, reserve_out, 0), gross);
            assert_eq!(amm_output_amount(input, reserve_in, reserve_out, 100), curve_fee);
            assert_eq!(amm_swap_net_output(input, reserve_in, reserve_out), net);
            assert_eq!(amm_spot_price(reserve_in, reserve_out), spot);
        }
    }

    #[test]
    fn price_band_allows_small_swaps_and_refuses_large_ones() {
        let (xfg, heat) = (8_000 * COIN, 1_000 * COIN);
        let exceeds = |sells_xfg, input| {
            let (reserve_in, reserve_out) = if sells_xfg { (xfg, heat) } else { (heat, xfg) };
            let output = amm_swap_net_output(input, reserve_in, reserve_out);
            swap_exceeds_price_band(sells_xfg, input, output, xfg, heat)
        };
        assert!(!exceeds(true, 3_000 * COIN));
        assert!(exceeds(true, 3_500 * COIN));
        assert!(!exceeds(false, 400 * COIN));
        assert!(exceeds(false, 450 * COIN));
    }
}
