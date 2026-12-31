#![allow(dead_code)]

mod base58;
mod crypto;
mod daemon;
mod fuegod;
mod keystore;
mod release;
mod scanner;
mod server;
mod supervisor;
mod swapd;
mod wallet_service;
mod wallet_slot;
mod walletd;

use clap::{Parser, Subcommand};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use crate::wallet_slot::WalletSlot;
use supervisor::{LocalConfig, Mode, NodeStatus, Supervisor};
use tokio::sync::watch;

pub const DEFAULT_P2P_PORT: u16 = 10808;
const SERVER_DRAIN: std::time::Duration = std::time::Duration::from_secs(5);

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

        #[arg(long)]
        local: bool,

        /// Launch xfg-swapd alongside fuegod (uses <wallet_dir>/swap_config.json
        /// unless overridden).
        #[arg(long)]
        swapd_config: Option<PathBuf>,

        /// Skip the xfg-swapd auto-launch even if a config is found.
        #[arg(long)]
        no_swapd: bool,

        /// Start with no wallet open; the GUI sends the vault seed with the
        /// `open_wallet` JSON-RPC method after unlock. Never creates master_seed.bin.
        #[arg(long)]
        await_wallet: bool,

        /// Path to a file containing the bearer token for walletd HTTP auth.
        #[arg(long)]
        auth_token_file: Option<PathBuf>,

        /// Port the local node listens on for peers.
        #[arg(long, default_value_t = DEFAULT_P2P_PORT)]
        p2p_port: u16,

        /// Stop, with the local node, when stdin reaches end of file.
        #[arg(long)]
        exit_with_parent: bool,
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

/// Turns true on the first request to stop: a signal, a Windows console event,
/// or end of file on stdin with `--exit-with-parent`.
fn stop_requests(
    exit_with_parent: bool,
) -> std::io::Result<(Arc<watch::Sender<bool>>, watch::Receiver<bool>)> {
    let (tx, rx) = watch::channel(false);
    let tx = Arc::new(tx);
    listen_for_signals(&tx)?;
    if exit_with_parent {
        let tx = Arc::clone(&tx);
        // A plain thread: a blocked read must not keep the runtime from exiting.
        std::thread::spawn(move || {
            let _ = std::io::copy(&mut std::io::stdin().lock(), &mut std::io::sink());
            log::info!("parent closed stdin; stopping");
            let _ = tx.send(true);
        });
    }
    Ok((tx, rx))
}

macro_rules! stop_on {
    ($tx:expr, $($stream:expr),+) => {$({
        let mut stream = $stream;
        let tx = Arc::clone($tx);
        tokio::spawn(async move {
            while stream.recv().await.is_some() {
                log::info!("stop requested");
                let _ = tx.send(true);
            }
        });
    })+};
}

#[cfg(unix)]
fn listen_for_signals(tx: &Arc<watch::Sender<bool>>) -> std::io::Result<()> {
    use tokio::signal::unix::{signal, SignalKind};
    stop_on!(
        tx,
        signal(SignalKind::terminate())?,
        signal(SignalKind::interrupt())?
    );
    Ok(())
}

#[cfg(windows)]
fn listen_for_signals(tx: &Arc<watch::Sender<bool>>) -> std::io::Result<()> {
    use tokio::signal::windows;
    stop_on!(
        tx,
        windows::ctrl_c()?,
        windows::ctrl_break()?,
        windows::ctrl_close()?,
        windows::ctrl_logoff()?,
        windows::ctrl_shutdown()?
    );
    Ok(())
}

/// Starts xfg-swapd once the node first answers, and stops it with walletd.
async fn run_swapd(
    config: PathBuf,
    host: String,
    port: u16,
    testnet: bool,
    node: Arc<NodeStatus>,
    mut stop: watch::Receiver<bool>,
) {
    while !node.answers() {
        tokio::select! {
            _ = stop.wait_for(|s| *s) => return,
            _ = tokio::time::sleep(std::time::Duration::from_secs(1)) => {}
        }
    }
    let process = match swapd::SwapdProcess::start(&config, &host, port, testnet) {
        Ok(process) => process,
        Err(e) => return log::warn!("xfg-swapd not started: {}", e),
    };
    tokio::select! {
        _ = stop.wait_for(|s| *s) => {}
        ready = swapd::SwapdProcess::wait_ready(std::time::Duration::from_secs(15)) => {
            if ready {
                log::info!("xfg-swapd started, rpc {}", swapd::SWAPD_RPC_PORT);
            } else {
                log::warn!("xfg-swapd did not become ready within 15s");
            }
            let _ = stop.wait_for(|s| *s).await;
        }
    }
    let _ = tokio::task::spawn_blocking(move || drop(process)).await;
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info")).init();

    let cli = Cli::parse();
    let wallet_dir = default_wallet_dir();
    std::fs::create_dir_all(&wallet_dir)?;

    match cli.command.unwrap_or(Commands::Status) {
        Commands::Serve { daemon_host, daemon_port, testnet, local, swapd_config, no_swapd, await_wallet, auth_token_file, p2p_port, exit_with_parent } => {
            let auth_token = match &auth_token_file {
                Some(p) => Some(read_auth_token_file(p)?),
                None => None,
            };
            let auth_token = auth_token.ok_or(
                "auth token required: pass --auth-token-file. refusing to serve unauthenticated",
            )?;
            // Signals are caught before anything is started that they must stop.
            let (request_stop, stop) = stop_requests(exit_with_parent)?;
            // Bound before the node is touched: a second walletd on this port
            // fails here and leaves the running node alone.
            let bind = format!("{}:{}", cli.host, cli.port);
            let listener = tokio::net::TcpListener::bind(&bind)
                .await
                .map_err(|e| format!("bind {}: {}", bind, e))?;

            let supervisor = local.then(|| {
                Supervisor::prepare(
                    LocalConfig {
                        data_dir: wallet_dir.join("fuegod"),
                        rpc_port: daemon_port,
                        p2p_port,
                        testnet,
                    },
                    &[cli.port, swapd::SWAPD_RPC_PORT],
                )
            });
            let (actual_host, actual_port, mode) = match &supervisor {
                Some(s) => ("127.0.0.1".to_string(), s.rpc_port(), Mode::Local),
                None => (daemon_host.clone(), daemon_port, Mode::Remote),
            };
            let daemon_url = format!("http://{}:{}", actual_host, actual_port);
            let node = Arc::new(NodeStatus::new(mode, actual_port));

            // 2. Wallet. Its state lives in the wallet dir root for the headless
            // --seed / master_seed.bin wallet (as before), under wallets/<id>/ otherwise.
            let slot = Arc::new(WalletSlot::new(wallet_dir.clone(), &daemon_url, testnet));
            if await_wallet {
                if cli.seed.is_some() {
                    return Err("--seed cannot be combined with --await-wallet".into());
                }
                // A master_seed.bin left by an older walletd held a wallet the GUI never
                // showed; keep syncing it so its funds can be swept (sweep_legacy_wallet).
                if let Some(seed) = read_seed_file(&wallet_dir) {
                    match slot.open_at(seed, &wallet_dir, true).await {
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
                slot.open_at(seed, &wallet_dir, false)
                    .await
                    .map_err(|e| format!("Failed to initialize SDK wallet: {}", e))?;
                if let Some(w) = slot.current().await {
                    log::info!("Wallet address: {}", w.lock().await.primary_address_string());
                }
            }

            let swapd_config = (!no_swapd)
                .then(|| swapd_config.or_else(|| swapd::find_swap_config(&wallet_dir)))
                .flatten();
            let swapd_task = swapd_config.map(|config| {
                tokio::spawn(run_swapd(
                    config,
                    actual_host.clone(),
                    actual_port,
                    testnet,
                    Arc::clone(&node),
                    stop.clone(),
                ))
            });
            let node_task = match supervisor {
                Some(s) => tokio::spawn(s.run(Arc::clone(&node), stop.clone())),
                None => tokio::spawn(supervisor::watch_remote(
                    daemon_url.clone(),
                    Arc::clone(&node),
                    stop.clone(),
                )),
            };

            let state = Arc::new(server::AppState {
                slot,
                fuegod_url: daemon_url,
                auth_token: Some(auth_token.into()),
                node: Arc::clone(&node),
            });
            let (close_server, server_closed) = tokio::sync::oneshot::channel::<()>();
            let mut server = tokio::spawn(server::run_server(state, listener, async {
                let _ = server_closed.await;
            }));

            let mut stop_wanted = stop.clone();
            // The server only ends early on failure; the node must still stop.
            let server_failure = tokio::select! {
                _ = stop_wanted.wait_for(|s| *s) => None,
                served = &mut server => Some(format!("server ended: {:?}", served)),
            };
            let _ = request_stop.send(true);
            // /health keeps answering `stopping` while the daemons save.
            node.set_stopping();
            if let Some(task) = swapd_task {
                let _ = task.await;
            }
            let _ = node_task.await;
            if let Some(failure) = server_failure {
                return Err(failure.into());
            }
            let _ = close_server.send(());
            let _ = tokio::time::timeout(SERVER_DRAIN, server).await;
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
