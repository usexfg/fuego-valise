//! The Fuego wallet service: run inside the app through `embedded`, or headless
//! by the `fuego_walletd` binary.

#![allow(dead_code)]

pub mod base58;
pub mod crypto;
pub mod daemon;
pub mod embedded;
pub mod fuegod;
pub mod keystore;
pub mod release;
pub mod scanner;
pub mod server;
pub mod supervisor;
pub mod swapd;
pub mod wallet_service;
pub mod wallet_slot;
pub mod walletd;

/// Where wallet state has always lived when the caller names no directory.
pub fn default_wallet_dir() -> std::path::PathBuf {
    directories::ProjectDirs::from("org", "usexfg", "fuego-wallet")
        .map(|d| d.data_local_dir().to_path_buf())
        .unwrap_or_else(|| std::path::PathBuf::from(".fuego-wallet"))
}
