#![allow(dead_code)]

mod amm;
mod base58;
mod crypto;
mod daemon;
mod fuegod;
mod keystore;
#[cfg(test)]
mod mock_fuegod;
mod node_link;
mod release;
mod scanner;
mod server;
mod swapd;
mod wallet_service;
mod wallet_slot;
mod walletd;

use clap::{Parser, Subcommand};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use crate::fuegod::{LocalNode, LocalNodeState};
use crate::node_link::NodeLink;
use crate::wallet_service::default_check_nodes;
use crate::wallet_slot::WalletSlot;

fn default_wallet_dir() -> PathBuf {
    directories::ProjectDirs::from("org", "usexfg", "fuego-wallet")
        .map(|d| d.data_local_dir().to_path_buf())
        .unwrap_or_else(|| PathBuf::from(".fuego-wallet"))
}

#[derive(Parser)]
#[command(name = "fuego-wallet", about = "Fuego-native wallet")]
struct Cli {
    #[arg(short = 'H', long, default_value = "127.0.0.1")]
    host: String,

#[arg(short = 'P', long, default_value_t = 18189)]
port: u16,

    #[arg(long)]
    seed: Option<String>,

    /// Where wallets and the local node keep their files. Android has no home
    /// directory to find one from.
    #[arg(long)]
    data_dir: Option<PathBuf>,

    #[command(subcommand)]
    command: Option<Commands>,
}

#[derive(Subcommand)]
enum Commands {
    Serve {
        #[arg(long, default_value = "207.244.247.64")]
        daemon_host: String,

        #[arg(long, default_value_t = 18180)]
        daemon_port: u16,

        #[arg(long)]
        testnet: bool,

        /// host:port of a node that confirms Hearth figures when the daemon is remote.
        /// Repeatable; replaces the built-in seed nodes.
        #[arg(long = "check-node")]
        check_nodes: Vec<String>,

        /// host:port of a node to move to when the daemon stops answering. Repeatable;
        /// without it the wallet stays with the daemon it was given.
        #[arg(long = "fallback-node", conflicts_with = "local")]
        fallback_nodes: Vec<String>,

        /// Run a fuegod of its own on --daemon-port.
        #[arg(long)]
        local: bool,

        /// Launch xfg-swapd alongside fuegod (uses <wallet_dir>/swap_config.json
        /// unless overridden).
        #[arg(long)]
        swapd_config: Option<PathBuf>,

        /// Owner-only file with the token xfg-swapd asks of its callers; without it
        /// XFG_SWAPD_RPC_TOKEN is used.
        #[arg(long)]
        swapd_token_file: Option<PathBuf>,

        /// Skip the xfg-swapd auto-launch even if a config is found.
        #[arg(long)]
        no_swapd: bool,

        /// Start with no wallet open; the GUI sends the vault seed with the
        /// `open_wallet` JSON-RPC method after unlock. Never creates master_seed.bin.
        #[arg(long)]
        await_wallet: bool,

        /// Stop once standard input closes, which it does when the app that started
        /// walletd ends, even by a crash.
        #[arg(long)]
        stop_with_parent: bool,

        /// Path to a file containing the bearer token for walletd HTTP auth.
        #[arg(long)]
        auth_token_file: Option<PathBuf>,
    },
    Status,
}


pub fn read_auth_token_file(path: &Path) -> Result<String, Box<dyn std::error::Error>> {
    let raw = std::fs::read_to_string(path)?;
    Ok(raw.trim().to_string())
}

fn read_seed_file(wallet_dir: &PathBuf) -> Option<[u8; 32]> {
    use zeroize::Zeroize;
    let mut data = std::fs::read(wallet_dir.join("master_seed.bin")).ok()?;
    let seed = (data.len() == 32).then(|| {
        let mut seed = [0u8; 32];
        seed.copy_from_slice(&data);
        seed
    });
    data.zeroize();
    seed
}

fn load_or_create_seed(wallet_dir: &PathBuf) -> Result<[u8; 32], Box<dyn std::error::Error>> {
    let seed_path = wallet_dir.join("master_seed.bin");
    if let Some(seed) = read_seed_file(wallet_dir) {
        return Ok(seed);
    }
    let mut seed = [0u8; 32];
    use rand::RngCore;
    rand::rngs::OsRng.fill_bytes(&mut seed);
    std::fs::write(&seed_path, &seed)?;
    #[cfg(unix)] {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&seed_path, std::fs::Permissions::from_mode(0o600));
    }
    log::info!("Created new wallet seed at {:?}", seed_path);
    Ok(seed)
}

/// Ends when whoever started walletd ends, on every system and however it ended.
async fn stdin_closed() {
    let (closed, wait) = tokio::sync::oneshot::channel();
    // Not tokio's stdin: its pending read would keep the process from exiting.
    std::thread::spawn(move || {
        let _ = std::io::copy(&mut std::io::stdin(), &mut std::io::sink());
        let _ = closed.send(());
    });
    let _ = wait.await;
}

async fn asked_to_stop(stop_with_parent: bool) {
    let parent_ended = async {
        match stop_with_parent {
            true => stdin_closed().await,
            false => std::future::pending().await,
        }
    };
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        let mut terminate = signal(SignalKind::terminate()).expect("listen for SIGTERM");
        tokio::select! {
            _ = terminate.recv() => {}
            _ = tokio::signal::ctrl_c() => {}
            _ = parent_ended => {}
        }
    }
    #[cfg(not(unix))]
    tokio::select! {
        _ = tokio::signal::ctrl_c() => {}
        _ = parent_ended => {}
    }
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info")).init();

    let cli = Cli::parse();
    let wallet_dir = cli.data_dir.clone().unwrap_or_else(default_wallet_dir);
    std::fs::create_dir_all(&wallet_dir)?;

    match cli.command.unwrap_or(Commands::Status) {
        Commands::Serve { daemon_host, daemon_port, testnet, check_nodes, fallback_nodes, local, swapd_config, swapd_token_file, no_swapd, await_wallet, stop_with_parent, auth_token_file } => {
            let auth_token = auth_token_file.as_deref().map(read_auth_token_file).transpose()?.ok_or(
                "auth token required: pass --auth-token-file. refusing to serve unauthenticated",
            )?;
            // Before anything else starts: a second walletd must not touch the first one's node.
            let bind = format!("{}:{}", cli.host, cli.port);
            let listener = tokio::net::TcpListener::bind(&bind)
                .await
                .map_err(|e| format!("bind {bind}: {e}"))?;
            log::info!("fuego-wallet listening on {bind}");
            // The app sends its token and seed only once it has read this line.
            println!("walletd holds its port");

            let (stop, stopped) = tokio::sync::watch::channel(false);
            let mut fuegod_supervisor = None;
            let node = if local {
                let fuegod = LocalNode { port: daemon_port, testnet, data_dir: wallet_dir.join("fuegod") };
                let (fuegod_state, state) = tokio::sync::watch::channel(LocalNodeState::default());
                let node = NodeLink::new(vec![fuegod.url()], testnet).with_local_node(state);
                fuegod_supervisor = Some(tokio::spawn(fuegod.supervise(fuegod_state, stopped)));
                node
            } else {
                let mut nodes = vec![format!("{daemon_host}:{daemon_port}")];
                for fallback in fallback_nodes {
                    if !nodes.contains(&fallback) {
                        nodes.push(fallback);
                    }
                }
                NodeLink::new(nodes.iter().map(|node| format!("http://{node}")).collect(), testnet)
            };
            tokio::spawn(node.clone().watch());

            // One chain's scan state must never be continued on the other chain.
            let state_dir = if testnet { wallet_dir.join("testnet") } else { wallet_dir.clone() };
            // Its state lives in the state dir root for the headless
            // --seed / master_seed.bin wallet, under wallets/<id>/ otherwise.
            let check_nodes =
                if check_nodes.is_empty() { default_check_nodes(testnet) } else { check_nodes };
            let slot = Arc::new(
                WalletSlot::new(state_dir.clone(), node.clone(), testnet)
                    .with_check_nodes(check_nodes),
            );
            if await_wallet {
                if cli.seed.is_some() {
                    return Err("--seed cannot be combined with --await-wallet".into());
                }
                // A master_seed.bin left by an older walletd held a wallet the GUI never
                // showed; keep syncing it so its funds can be swept (sweep_legacy_wallet).
                if let Some(seed) = read_seed_file(&wallet_dir) {
                    match slot.open_at(seed, &state_dir, true).await {
                        Ok(id) => log::info!("legacy walletd wallet {} found (master_seed.bin)", id),
                        Err(e) => log::warn!("legacy master_seed.bin wallet not opened: {}", e),
                    }
                }
                log::info!("waiting for open_wallet");
            } else {
                let seed = match &cli.seed {
                    Some(s) => {
                        let bytes = hex::decode(s.trim_start_matches("0x"))
                            .map_err(|e| format!("invalid seed hex: {}", e))?;
                        if bytes.len() != 32 {
                            return Err(format!("seed must be 32 bytes").into());
                        }
                        let mut seed = [0u8; 32];
                        seed.copy_from_slice(&bytes);
                        seed
                    }
                    None => load_or_create_seed(&wallet_dir)?,
                };
                slot.open_at(seed, &state_dir, false)
                    .await
                    .map_err(|e| format!("Failed to initialize SDK wallet: {}", e))?;
                if let Some(w) = slot.current().await {
                    log::info!("Wallet address: {}", w.lock().await.primary_address_string());
                }
            }

            let swapd = (!no_swapd)
                .then(|| swapd_config.or_else(|| swapd::find_swap_config(&wallet_dir)))
                .flatten()
                .map(|config| {
                    let host = if local { "127.0.0.1" } else { &daemon_host };
                    swapd::SwapdProcess::start(&config, swapd_token_file.as_deref(), host, daemon_port, testnet)
                });
            if let Some(Err(e)) = &swapd {
                log::warn!("xfg-swapd not started: {e}");
            }

            let served = tokio::select! {
                served = server::run_server(slot.clone(), node, listener, Some(auth_token)) => served,
                _ = asked_to_stop(stop_with_parent) => Ok(()),
            };
            log::info!("stopping");
            slot.shut_down().await;
            let _ = stop.send(true);
            if let Some(supervisor) = fuegod_supervisor {
                let _ = supervisor.await;
            }
            served?;
        }

        Commands::Status => {
            println!("Wallet dir: {:?}", wallet_dir);
            let seed_path = wallet_dir.join("master_seed.bin");
            println!("Seed: {}", if seed_path.exists() { "exists" } else { "not found" });
            println!("Use 'fuego-wallet serve' to start.");
        }
    }

    Ok(())
}
