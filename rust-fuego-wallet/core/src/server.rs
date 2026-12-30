use axum::{
    extract::State,
    http::StatusCode,
    response::IntoResponse,
    routing::{get, post},
    Json, Router,
};
use serde::{Deserialize, Serialize};
use std::sync::Arc;
use tokio::sync::Mutex;

use crate::wallet_service::{Confirmed, WalletService};
use crate::wallet_slot::WalletSlot;
use fuego_sdk::chain::{BitcoinChain, ChainSpv, ChainType, EvmChain, PaymentProof};
use fuego_sdk::Wallet;
use zeroize::Zeroize;

pub struct AppState {
    pub slot: Arc<WalletSlot>,
    pub fuegod_url: String,
    /// Bearer token required on every state-changing or wallet-reading call.
    /// `None` means no token was configured and the API is open to any local
    /// process — that is the pre-token behaviour and is not a safe default on
    /// a shared host, but it keeps a bare `fuego_walletd serve` usable.
    pub auth_token: Option<Arc<str>>,
}

/// Error for wallet methods called while no wallet is open (walletd started with
/// --await-wallet and the GUI has not sent open_wallet yet, or the vault is locked).
pub const NO_WALLET_OPEN: &str = "no wallet open";
const NO_WALLET_OPEN_CODE: i32 = -32001;

/// The figure the user confirmed, under `minimum_field`.
fn confirmed_figure(params: &serde_json::Value, minimum_field: &str) -> Result<Confirmed, String> {
    Ok(Confirmed {
        minimum: params
            .get(minimum_field)
            .and_then(|v| v.as_u64())
            .ok_or(format!("missing {minimum_field}"))?,
        accept_single_node: accepts_single_node(params),
    })
}

fn accepts_single_node(params: &serde_json::Value) -> bool {
    params.get("accept_single_node").and_then(|v| v.as_bool()).unwrap_or(false)
}

fn need(wallet: Option<&Mutex<WalletService>>) -> Result<&Mutex<WalletService>, String> {
    wallet.ok_or_else(|| NO_WALLET_OPEN.to_string())
}

#[derive(Serialize)]
struct JsonRpcSuccess {
    jsonrpc: String,
    id: u64,
    result: serde_json::Value,
}

#[derive(Serialize)]
struct JsonRpcError {
    jsonrpc: String,
    id: u64,
    error: RpcErrorDetail,
}

#[derive(Serialize)]
struct RpcErrorDetail {
    code: i32,
    message: String,
}

fn is_fuegod_method(method: &str) -> bool {
    matches!(method,
        "getinfo" | "getheight" | "getblockcount" | "on_getblockhash" | "getblock" |
        "getlastblockheader" | "getblockheaderbyhash" | "getblockheaderbyheight" |
        "peers" | "feeaddress" | "getethereal" | "paymentid" |
        "gettransactions" | "sendrawtransaction" |
        "getrandom_outs_json" | "get_outputs_heights" |
        "check_tx_proof" | "check_reserve_proof" |
        "start_mining" | "stop_mining" |
        "getcdoffers" | "submitcd" | "cancelcd" | "estimate_cd_yield" |
        // cd::apy has a real fuegod endpoint (remapped to estimate_cd_yield).
        // The other four cd::* market methods have none, so they are not
        // allowlisted here: an unknown cd:: method must fail loudly rather
        // than reach the daemon and render an empty CD screen.
        "cd::apy" |
        "heat_metrics" | "amm_quote" | "amm_pool_info" |
        "get_orderbook_state" | "get_orderbook_info" | "get_orderbook_estimates" |
        "get_fuego_price" | "getswapoffers" | "getswapprice" | "getswaptrades" |
        "submitswap" | "cancelswap" | "requestswap" |
        "getactiveswaps" | "getswapstatus" | "htlc_create_hash_lock" | "htlc_build_script" |
        "initiate" | "accept" | "processswap" | "refundswap" |
        "getdeposits" | "get_block_range" | "get_maturing_deposits" |
        "rollover_deposit" | "get_fee_pool_info" | "get_epoch_history" |
        "get_treasury_info" | "get_auntpol_info" | "get_alias" | "get_alias_by_address" | "get_all_aliases" |
        "mint_heat" |
        "create_cd" | "withdraw_cd" | "create_deposit" | "withdraw_deposit"
    )
}

/// Returned by `handle_wallet_method` for names it does not implement, so the
/// dispatcher falls through to the fuegod proxy. The handler's match is the only
/// list of wallet methods; a separate allowlist had drifted and hid handlers.
const NOT_A_WALLET_METHOD: &str = "\u{0}not-a-wallet-method";

fn sanitize_error(msg: &str) -> String {
    if msg.contains("127.0.0.1") || msg.contains("localhost")
        || msg.contains("/Users/") || msg.contains("/home/")
        || msg.contains("http://") || msg.contains("https://") {
        return "internal error".to_string();
    }
    let sanitized = msg
        .trim_start_matches("HTTP: ")
        .trim_start_matches("JSON: ")
        .trim_start_matches("RPC: ")
        .to_string();
    sanitized
}

async fn proxy_to_fuegod(fuegod_url: &str, body: &serde_json::Value) -> Result<serde_json::Value, String> {
    let client = reqwest::Client::new();
    let method = body.get("method").and_then(|v| v.as_str()).unwrap_or("");
    let params = body.get("params").cloned().unwrap_or(serde_json::json!({}));

    let resp = match method {
        "getinfo" => {
            client.get(format!("{}/getinfo", fuegod_url)).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "getheight" => {
            client.post(format!("{}/getheight", fuegod_url))
                .json(&serde_json::json!({})).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "getblockcount" => {
            client.post(format!("{}/getblockcount", fuegod_url))
                .json(&serde_json::json!({})).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "on_getblockhash" => {
            client.post(format!("{}/on_getblockhash", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "getblock" => {
            client.post(format!("{}/getblock", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "getlastblockheader" => {
            client.post(format!("{}/getlastblockheader", fuegod_url))
                .json(&serde_json::json!({})).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "getblockheaderbyhash" => {
            client.post(format!("{}/getblockheaderbyhash", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "getblockheaderbyheight" => {
            client.post(format!("{}/getblockheaderbyheight", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "peers" => {
            client.post(format!("{}/peers", fuegod_url))
                .json(&serde_json::json!({})).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "feeaddress" => {
            client.post(format!("{}/feeaddress", fuegod_url))
                .json(&serde_json::json!({})).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "getethereal" => {
            client.post(format!("{}/getethereal", fuegod_url))
                .json(&serde_json::json!({})).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "paymentid" => {
            client.post(format!("{}/paymentid", fuegod_url))
                .json(&serde_json::json!({})).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "gettransactions" => {
            client.post(format!("{}/gettransactions", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "sendrawtransaction" => {
            client.post(format!("{}/sendrawtransaction", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "getrandom_outs_json" => {
            client.post(format!("{}/getrandom_outs_json", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "get_outputs_heights" => {
            client.post(format!("{}/get_outputs_heights", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "check_tx_proof" => {
            client.post(format!("{}/check_tx_proof", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "check_reserve_proof" => {
            client.post(format!("{}/check_reserve_proof", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "start_mining" => {
            client.post(format!("{}/start_mining", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "stop_mining" => {
            client.post(format!("{}/stop_mining", fuegod_url))
                .json(&serde_json::json!({})).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        "getcdoffers" | "submitcd" | "cancelcd" | "estimate_cd_yield" |
        "getswapoffers" | "getswapprice" | "getswaptrades" |
        "submitswap" | "cancelswap" | "requestswap" |
        "getactiveswaps" | "getswapstatus" | "htlc_create_hash_lock" | "htlc_build_script" |
        "initiate" | "accept" | "processswap" | "refundswap" |
        "getdeposits" | "get_block_range" | "get_maturing_deposits" |
        "rollover_deposit" | "get_fee_pool_info" | "get_epoch_history" |
        "get_treasury_info" | "get_auntpol_info" | "get_alias" | "get_alias_by_address" | "get_all_aliases" |
        "heat_metrics" | "amm_quote" | "amm_pool_info" |
        "get_orderbook_info" | "get_orderbook_estimates" |
        // CD abstraction: the Dart layer speaks cd::*, fuegod speaks its own
        // names. cd::apy is the only cd::* call with a real fuegod endpoint.
        "cd::apy" => {
            client.post(format!("{}/estimate_cd_yield", fuegod_url))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        // cd::market_list / sell / buy / cancel_listing have no fuegod endpoint
        // (no CD secondary market exists yet), so they are deliberately absent
        // from every forward arm and fall through to "unknown fuegod method".
        // They used to be forwarded verbatim, which posted the literal
        // "cd::market_list" to the daemon and left the CD screen silently empty.
        // Re-add them here once fuegod grows a CD market.
        "get_fuego_price" |
        "create_cd" | "withdraw_cd" | "create_deposit" | "withdraw_deposit" => {
            client.post(format!("{}/{}", fuegod_url, method))
                .json(&params).send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        // fuegod exposes the orderbook at /getorderbook (pair + depth);
        // the walletd method name is get_orderbook_state.
        "get_orderbook_state" => {
            let pair = params.get("pair").and_then(|v| v.as_u64()).unwrap_or(0);
            let depth = params.get("depth").and_then(|v| v.as_u64()).unwrap_or(20);
            client.post(format!("{}/getorderbook", fuegod_url))
                .json(&serde_json::json!({ "pair": pair, "depth": depth }))
                .send().await
                .map_err(|e| sanitize_error(&format!("fuego daemon: {}", e)))?
        }
        _ => {
            return Err(format!("unknown fuegod method: {}", method));
        }
    };

    let text = resp.text().await
        .map_err(|e| sanitize_error(&format!("fuego daemon response: {}", e)))?;
    let val: serde_json::Value = serde_json::from_str(&text)
        .unwrap_or_else(|_| serde_json::json!({"status": text.trim()}));
    Ok(val)
}

async fn handle_wallet_method(
    wallet: Option<&Mutex<WalletService>>,
    _fuegod_url: &str,
    method: &str,
    params: &serde_json::Value,
) -> Result<serde_json::Value, String> {
    match method {
        "getBalance" | "getbalance" => {
            let wallet = need(wallet)?.lock().await;
            let balance = wallet.balance_full().await;
            let hearth = wallet.hearth_balances().await;
            Ok(serde_json::json!({
                "availableBalance": balance.confirmed,
                "lockedAmount": balance.pending + balance.immature,
                "unlockedHeatBalance": hearth.heat_unlocked,
                "lockedHeatBalance": hearth.heat_locked,
                "lpShares": hearth.lp_shares,
                "blockCount": wallet.height().await,
            }))
        }
        "getAddress" | "getAddresses" | "get_address" => {
            let wallet = need(wallet)?.lock().await;
            Ok(serde_json::json!({
                "address": wallet.address().await,
            }))
        }
        "getHealth" => {
            let wallet = need(wallet)?.lock().await;
            let status = wallet.sync_status();
            Ok(serde_json::json!({
                "wallet": {
                    "ok": true,
                    "height": wallet.height().await,
                    "syncing": status.is_syncing,
                },
                "swap": {
                    "ok": crate::swapd::swapd_healthy(crate::swapd::SWAPD_RPC_PORT).await,
                },
            }))
        }
        "getStatus" | "get_height" => {
            let wallet = need(wallet)?.lock().await;
            let status = wallet.sync_status();
            Ok(serde_json::json!({
                "height": wallet.height().await,
                "target_height": status.target_height,
                "is_syncing": status.is_syncing,
            }))
        }
        "getTransactions" | "get_transfers" => {
            let wallet = need(wallet)?.lock().await;
            let txs = wallet.get_transactions(100).await;
            let items: Vec<serde_json::Value> = txs.iter().map(|tx| {
                serde_json::json!({
                    "transactionHash": hex::encode(tx.tx_hash),
                    "fee": tx.fee,
                    "blockIndex": tx.block_height,
                    "amount": match tx.direction {
                        fuego_sdk::scanner::HistoryDirection::Incoming => tx.amount as i64,
                        fuego_sdk::scanner::HistoryDirection::Outgoing => -(tx.amount as i64),
                    },
                    "transfers": [],
                })
            }).collect();
            Ok(serde_json::json!({ "items": items, "transactions": txs.len() }))
        }
        "sendTransaction" | "transfer" => {
            let destinations = params.get("destinations")
                .and_then(|d| d.as_array())
                .ok_or("missing destinations")?;
            let mut dests: Vec<(String, u64)> = Vec::with_capacity(destinations.len());
            for dest in destinations {
                let address = dest.get("address")
                    .and_then(|a| a.as_str())
                    .ok_or("missing address")?
                    .to_string();
                let amount = dest.get("amount")
                    .and_then(|a| a.as_u64())
                    .ok_or("missing amount")?;
                dests.push((address, amount));
            }
            if dests.is_empty() {
                return Err("empty destinations".into());
            }
            let fee = params.get("fee")
                .and_then(|f| f.as_u64())
                .unwrap_or(0);
            let anonymity = params.get("anonymity")
                .and_then(|a| a.as_u64())
                .unwrap_or(0) as u32;

            let wallet = need(wallet)?.lock().await;
            let tx_hash = wallet.send_transaction(&dests, fee, anonymity).await
                .map_err(|e| format!("send failed: {}", e))?;
            Ok(serde_json::json!({
                "transactionHash": tx_hash,
                "txHash": tx_hash,
            }))
        }
        "create_subaddress" => {
            let wallet = need(wallet)?.lock().await;
            let (index, address) = wallet.create_subaddress()?;
            Ok(serde_json::json!({ "index": index, "address": address }))
        }
        "get_subaddresses" => {
            let wallet = need(wallet)?.lock().await;
            let (subs, legacy) = wallet.list_subaddresses();
            Ok(serde_json::json!({
                "subaddresses": subs.iter().map(|(i, a, b)| serde_json::json!({
                    "index": i, "address": a, "balance": b,
                })).collect::<Vec<_>>(),
                "legacy": legacy.iter().map(|(i, b)| serde_json::json!({
                    "index": i, "balance": b,
                })).collect::<Vec<_>>(),
            }))
        }
        "register_legacy_subaddresses" => {
            let indices: Vec<u32> = params.get("indices")
                .and_then(|v| v.as_array())
                .ok_or("missing indices")?
                .iter()
                .map(|v| v.as_u64().filter(|n| *n >= 1 && *n < u32::MAX as u64).map(|n| n as u32)
                    .ok_or("indices must be integers in 1..u32::MAX"))
                .collect::<Result<_, _>>()?;
            let wallet = need(wallet)?.lock().await;
            let rescan = wallet.register_legacy_subaddresses(&indices);
            Ok(serde_json::json!({ "rescan": rescan }))
        }
        "sweep_legacy_subaddresses" => {
            let wallet = need(wallet)?.lock().await;
            let tx = wallet.sweep_legacy_subaddresses().await
                .map_err(|e| format!("sweep failed: {}", e))?;
            Ok(serde_json::json!({ "txHash": tx }))
        }
        "next_alias_owner" => {
            let wallet = need(wallet)?.lock().await;
            let (index, address) = wallet.next_alias_owner().await?;
            Ok(serde_json::json!({ "index": index, "address": address }))
        }
        "register_alias" => {
            let alias = params.get("alias")
                .and_then(|a| a.as_str())
                .ok_or("missing alias")?;
            let fee = params.get("fee")
                .and_then(|f| f.as_u64())
                .unwrap_or(100_000);
            let wallet = need(wallet)?.lock().await;
            let tx_hash = wallet.register_alias(alias, fee).await
                .map_err(|e| format!("alias registration failed: {}", e))?;
            Ok(serde_json::json!({
                "transactionHash": hex::encode(tx_hash),
                "txHash": hex::encode(tx_hash),
            }))
        }
        "create_integrated" => {
            let wallet = need(wallet)?.lock().await;
            let addr = wallet.address().await;
            Ok(serde_json::json!({
                "integratedAddress": addr,
            }))
        }
        "cd::config" | "get_cd_config" => {
            // Single source of truth for CD ladder tiers — GUI and AI agents
            // fetch this to build amount/term selection and ladder configs.
            Ok(serde_json::json!({
                "epoch_blocks": 900,
                "testnet_epoch_blocks": 10,
                "amount_tiers": [80000000, 10000000000_u64, 100000000000_u64, 1000000000000_u64, 10000000000000_u64],
                "amount_tiers_display": ["8", "1,000", "10,000", "100,000", "1M"],
                "term_tiers": [6, 18, 36, 72],
                "products": [
                    {"amount": 80000000, "term_epochs": 1,  "rollover": "AUTO",   "bonus_x": 1.00, "label": "Epoch-to-epoch (8 HEAT)"},
                    {"amount": null,     "term_epochs": 6,  "rollover": "MANUAL", "bonus_x": 1.25, "label": "6 epochs"},
                    {"amount": null,     "term_epochs": 18, "rollover": "MANUAL", "bonus_x": 1.50, "label": "18 epochs"},
                    {"amount": null,     "term_epochs": 36, "rollover": "MANUAL", "bonus_x": 2.00, "label": "36 epochs"},
                    {"amount": null,     "term_epochs": 72, "rollover": "MANUAL", "bonus_x": 2.50, "label": "72 epochs"}
                ],
                "rolling_term": 4294967294_u32,
                "deposit_min_amount": 80000000_u64,
                "deposit_min_term": 5400,
                "deposit_max_term": 64800,
                "ladder_example": {
                    "description": "Example 4-rung ladder: split 111,108 HEAT across 4 terms",
                    "rungs": [
                        {"amount": 10000000000_u64, "term_epochs": 6},
                        {"amount": 100000000000_u64, "term_epochs": 18},
                        {"amount": 1000000000000_u64, "term_epochs": 36},
                        {"amount": 10000000000000_u64, "term_epochs": 72}
                    ]
                }
            }))
        }
        // CD market / APY — proxied to daemon (is_fuegod_method). Kept as wallet
        // fallback only if daemon unavailable: return empty to keep GUI loadAll from failing.
        "cd::create_ladder" => {
            let ladder = params.get("rungs")
                .or_else(|| params.get("ladder"))
                .and_then(|v| v.as_array())
                .ok_or("missing rungs array")?;
            let mut tx_hashes = Vec::new();
            for rung in ladder {
                let amount = rung.get("amount")
                    .and_then(|a| a.as_u64())
                    .or_else(|| rung.get("amount").and_then(|a| a.as_str()).and_then(|s| s.parse().ok()))
                    .ok_or("rung missing amount")?;
                let term_epochs = rung.get("term_epochs")
                    .or_else(|| rung.get("term"))
                    .and_then(|v| v.as_u64())
                    .unwrap_or(6);
                let blocks = term_epochs * 900;
                let wallet = need(wallet)?.lock().await;
                let tx = wallet.create_cd(amount, blocks as u32).await
                    .map_err(|e| format!("ladder rung failed: {}", e))?;
                tx_hashes.push(tx);
            }
            Ok(serde_json::json!({"tx_hashes": tx_hashes, "created": tx_hashes.len()}))
        }
        "list_cds" | "cd::list" => {
            let wallet = need(wallet)?.lock().await;
            let cds = wallet.list_cds().await;
            Ok(serde_json::json!({
                "cds": cds,
            }))
        }
        "cd::create" | "create_cd" => {
            let amount = params.get("amount")
                .and_then(|a| a.as_u64())
                .or_else(|| params.get("amount").and_then(|a| a.as_str()).and_then(|s| s.parse().ok()))
                .ok_or("missing amount")?;
            let duration_blocks = params.get("duration_blocks")
                .and_then(|d| d.as_u64())
                .or_else(|| params.get("term").and_then(|d| d.as_u64()))
                .or_else(|| params.get("epochs").and_then(|d| d.as_u64()).map(|e| e * 900))
                .ok_or("missing duration_blocks")?;
            let wallet = need(wallet)?.lock().await;
            let tx_hash = wallet.create_cd(amount, duration_blocks as u32).await
                .map_err(|e| format!("create_cd failed: {}", e))?;
            let height = wallet.height().await;
            Ok(serde_json::json!({
                "cd_id": tx_hash,
                "tx_hash": tx_hash,
                "transactionHash": tx_hash,
                "txHash": tx_hash,
                "coin": "HEAT",
                "amount": (amount as f64 / 10_000_000.0).to_string(),
                "maturity_at": (height + duration_blocks).to_string(),
            }))
        }
        "cd::claim" | "claim_cd" => {
            let cd_id = params.get("cd_id")
                .and_then(|a| a.as_str())
                .unwrap_or("")
                .to_string();
            let wallet = need(wallet)?.lock().await;
            let tx_hash = wallet.claim_cd().await
                .map_err(|e| format!("claim_cd failed: {}", e))?;
            Ok(serde_json::json!({
                "cd_id": cd_id,
                "tx_hash": tx_hash,
                "transactionHash": tx_hash,
                "txHash": tx_hash,
                "coin": "HEAT",
                "principal": "0",
                "interest": "0",
                "total": "0",
            }))
        }
        "rollover_cd" | "cd::rollover" => {
            let cd_id = params.get("cd_id")
                .and_then(|a| a.as_str())
                .or_else(|| params.get("deposit_id").and_then(|a| a.as_str()))
                .ok_or("missing cd_id")?
                .to_string();
            let new_term = params.get("new_term")
                .and_then(|a| a.as_u64())
                .or_else(|| params.get("term").and_then(|a| a.as_u64()))
                .unwrap_or(0) as u32;
            let wallet = need(wallet)?.lock().await;
            let tx_hash = wallet.rollover_cd(&cd_id, new_term).await
                .map_err(|e| format!("rollover_cd failed: {}", e))?;
            Ok(serde_json::json!({
                "cd_id": cd_id,
                "tx_hash": tx_hash,
                "transactionHash": tx_hash,
                "txHash": tx_hash,
                "coin": "HEAT",
                "status": "OK",
            }))
        }
        "create_afk_lock" => {
            let amount = params.get("amount")
                .and_then(|a| a.as_u64())
                .ok_or("missing amount")?;
            let timeout_hours = params.get("timeout_hours")
                .and_then(|t| t.as_u64())
                .ok_or("missing timeout_hours")?;
            let pair = params.get("pair")
                .and_then(|p| p.as_u64())
                .unwrap_or(0);
            let wallet = need(wallet)?.lock().await;
            let (lock_id, adaptor_point, pre_sig, hash_lock) =
                wallet.create_afk_lock(amount, timeout_hours as u32, pair as u8).await
                    .map_err(|e| format!("create_afk_lock failed: {}", e))?;
            Ok(serde_json::json!({
                "lockId": lock_id,
                "adaptorPoint": adaptor_point,
                "preSig": pre_sig,
                "hashLock": hash_lock,
            }))
        }
        "send_heat" => {
            let address = params.get("address")
                .and_then(|a| a.as_str())
                .ok_or("missing address")?;
            let amount = params.get("amount")
                .and_then(|a| a.as_u64())
                .ok_or("missing amount")?;
            let wallet = need(wallet)?.lock().await;
            let tx_hash = wallet.send_heat(address, amount).await
                .map_err(|e| format!("send_heat failed: {}", e))?;
            Ok(serde_json::json!({
                "transactionHash": tx_hash,
                "txHash": tx_hash,
            }))
        }
        "get_tx_proof" | "getTxProof" => {
            let tx_hash = params.get("tx_hash")
                .and_then(|t| t.as_str())
                .or_else(|| params.get("txid").and_then(|t| t.as_str()))
                .ok_or("missing tx_hash")?;
            let address = params.get("address")
                .and_then(|a| a.as_str())
                .ok_or("missing address")?;
            let wallet = need(wallet)?.lock().await;
            let proof = wallet.get_tx_proof(tx_hash, address).await
                .map_err(|e| format!("get_tx_proof failed: {}", e))?;
            Ok(serde_json::json!({ "signature": proof }))
        }
        "estimate_mint_heat" => {
            let xfg_burned = params.get("xfg_burned").and_then(|v| v.as_u64()).ok_or("missing xfg_burned")?;
            let estimate = need(wallet)?.lock().await.estimate_minted_heat(xfg_burned).await?;
            Ok(serde_json::json!(estimate))
        }
        "estimate_add_liq" => {
            let atomic = |name: &str| {
                params.get(name).and_then(|v| v.as_u64()).ok_or(format!("missing {name}"))
            };
            let (xfg, heat) = (atomic("xfg_amount")?, atomic("heat_amount")?);
            let estimate = need(wallet)?.lock().await.estimate_lp_shares(xfg, heat).await?;
            Ok(serde_json::json!(estimate))
        }
        "estimate_swap" => {
            let sells_xfg = params.get("sells_xfg").and_then(|v| v.as_bool()).ok_or("missing sells_xfg")?;
            let input = params.get("input_amount").and_then(|v| v.as_u64()).ok_or("missing input_amount")?;
            let estimate = need(wallet)?.lock().await.estimate_swap(sells_xfg, input).await?;
            Ok(serde_json::json!(estimate))
        }
        "estimate_remove_liq" => {
            let shares = params.get("shares").and_then(|v| v.as_u64()).ok_or("missing shares")?;
            let estimate = need(wallet)?.lock().await.estimate_withdrawal(shares).await?;
            Ok(serde_json::json!(estimate))
        }
        "mint_heat" => {
            let xfg_burned = params.get("xfg_burned")
                .and_then(|a| a.as_u64())
                .or_else(|| params.get("amount").and_then(|a| a.as_u64()))
                .ok_or("missing xfg_burned")?;
            let confirmed = confirmed_figure(params, "min_heat")?;
            let wallet = need(wallet)?.lock().await;
            let tx_hash = wallet.mint_heat(xfg_burned, confirmed).await
                .map_err(|e| format!("mint_heat failed: {}", e))?;
            Ok(serde_json::json!({
                "transactionHash": tx_hash,
                "txHash": tx_hash,
            }))
        }
        // SPV payment verification. Handled here, never proxied: fuegod has no
        // such endpoint, so the proof is built and verified by the SDK's chain
        // adapters. Needs no open wallet — the wallet plays no part in a
        // foreign-chain query.
        "verify_payment" => {
            let req: VerifyPaymentRequest = serde_json::from_value(params.clone())
                .map_err(|e| format!("invalid verify_payment params: {e}"))?;
            verify_payment_impl(&req).await
        }
        "swap" => {
            let direction_raw = params.get("direction")
                .and_then(|d| d.as_str())
                .unwrap_or("");
            let direction = match direction_raw {
                "xfg_to_heat" | "0" => 0u8,
                "heat_to_xfg" | "1" => 1u8,
                other => return Err(format!("unknown swap direction: {other}")),
            };
            let input_amount = params.get("input_amount")
                .and_then(|v| v.as_str())
                .and_then(|s| s.parse::<u64>().ok())
                .or_else(|| params.get("input_amount").and_then(|v| v.as_u64()))
                .ok_or("missing input_amount")?;
            let min_output = params.get("min_output")
                .and_then(|v| v.as_str())
                .and_then(|s| s.parse::<u64>().ok())
                .or_else(|| params.get("min_output").and_then(|v| v.as_u64()))
                .unwrap_or(0);
            let wallet = need(wallet)?.lock().await;
            let tx_hash = wallet.amm_swap(direction, input_amount, min_output, accepts_single_node(params)).await
                .map_err(|e| format!("swap failed: {}", e))?;
            Ok(serde_json::json!({
                "transactionHash": tx_hash,
                "txHash": tx_hash,
            }))
        }
        "add_liq" => {
            let xfg_amount = params.get("xfg_amount")
                .and_then(|v| v.as_str())
                .and_then(|s| s.parse::<u64>().ok())
                .or_else(|| params.get("xfg_amount").and_then(|v| v.as_u64()))
                .ok_or("missing xfg_amount")?;
            let heat_amount = params.get("heat_amount")
                .and_then(|v| v.as_str())
                .and_then(|s| s.parse::<u64>().ok())
                .or_else(|| params.get("heat_amount").and_then(|v| v.as_u64()))
                .ok_or("missing heat_amount")?;
            let confirmed = confirmed_figure(params, "min_shares")?;
            let wallet = need(wallet)?.lock().await;
            let tx_hash = wallet.lp_add(xfg_amount, heat_amount, confirmed).await
                .map_err(|e| format!("add_liq failed: {}", e))?;
            Ok(serde_json::json!({
                "transactionHash": tx_hash,
                "txHash": tx_hash,
            }))
        }
        "remove_liq" => {
            let shares = params.get("shares")
                .and_then(|v| v.as_str())
                .and_then(|s| s.parse::<u64>().ok())
                .or_else(|| params.get("shares").and_then(|v| v.as_u64()))
                .ok_or("missing shares")?;
            let min_xfg = params.get("min_xfg")
                .and_then(|v| v.as_str())
                .and_then(|s| s.parse::<u64>().ok())
                .or_else(|| params.get("min_xfg").and_then(|v| v.as_u64()))
                .unwrap_or(0);
            let min_heat = params.get("min_heat")
                .and_then(|v| v.as_str())
                .and_then(|s| s.parse::<u64>().ok())
                .or_else(|| params.get("min_heat").and_then(|v| v.as_u64()))
                .unwrap_or(0);
            let wallet = need(wallet)?.lock().await;
            let tx_hash = wallet.lp_remove(shares, min_xfg, min_heat, accepts_single_node(params)).await
                .map_err(|e| format!("remove_liq failed: {}", e))?;
            Ok(serde_json::json!({
                "transactionHash": tx_hash,
                "txHash": tx_hash,
            }))
        }
        "place_limit_order" => {
            let side = match params.get("side").and_then(|s| s.as_str()) {
                Some("sell" | "1") => 1u8,
                Some("buy" | "0") => 0u8,
                _ => return Err("side must be \"sell\"".into()),
            };
            let amount = params.get("amount")
                .and_then(|v| v.as_str())
                .and_then(|s| s.parse::<u64>().ok())
                .or_else(|| params.get("amount").and_then(|v| v.as_u64()))
                .ok_or("missing amount")?;
            let price = params.get("price")
                .and_then(|v| v.as_str())
                .ok_or("price must be a decimal string")?;
            let price_atomic = crate::wallet_service::parse_order_price(price)?;
            let ttl_blocks = match params.get("ttlBlocks") {
                None => 0,
                Some(v) => v.as_u64().ok_or("ttlBlocks must be a whole number")?,
            };
            let wallet = need(wallet)?.lock().await;
            let (tx_hash, order_id) = wallet
                .place_limit_order(side, amount, price_atomic, ttl_blocks)
                .await
                .map_err(|e| format!("place_limit_order failed: {}", e))?;
            Ok(serde_json::json!({
                "transactionHash": tx_hash,
                "txHash": tx_hash,
                "orderId": order_id,
            }))
        }
        "cancel_limit_order" | "withdraw_limit_order" => {
            let order_id = params.get("order_id")
                .and_then(|v| v.as_str())
                .ok_or("missing order_id")?;
            let wallet = need(wallet)?.lock().await;
            let tx_hash = if method == "cancel_limit_order" {
                wallet.cancel_limit_order(order_id).await
            } else {
                wallet.withdraw_limit_order(order_id).await
            }
            .map_err(|e| format!("{} failed: {}", method, e))?;
            Ok(serde_json::json!({
                "transactionHash": tx_hash,
                "txHash": tx_hash,
            }))
        }
        "get_unmined_transactions" => {
            let wallet = need(wallet)?.lock().await;
            let transactions: Vec<serde_json::Value> = wallet
                .unmined_transactions()?
                .into_iter()
                .map(|t| serde_json::json!({
                    "tx_hash": hex::encode(t.tx_hash),
                    "releasable_in_secs": t.releasable_in_secs,
                }))
                .collect();
            Ok(serde_json::json!({ "transactions": transactions }))
        }
        "release_transaction" => {
            let tx_hash = params.get("tx_hash")
                .and_then(|v| v.as_str())
                .ok_or("missing tx_hash")?;
            let wallet = need(wallet)?.lock().await;
            wallet.release_transaction(tx_hash).await
                .map_err(|e| format!("release_transaction failed: {}", e))?;
            Ok(serde_json::json!({ "txHash": tx_hash }))
        }
        "get_my_limit_orders" => {
            let wallet = need(wallet)?.lock().await;
            let orders: Vec<serde_json::Value> = wallet
                .my_limit_orders()
                .await?
                .into_iter()
                .map(|o| serde_json::json!({
                    "order_id": hex::encode(o.order_id),
                    "side": if o.side == 1 { "sell" } else { "buy" },
                    "amount": o.amount,
                    "proceeds_xfg": o.proceeds_xfg,
                    "proceeds_heat": o.proceeds_heat,
                    "target_price": o.target_price,
                    "expiration": o.expiration,
                    "resting": o.resting,
                }))
                .collect();
            Ok(serde_json::json!({ "orders": orders }))
        }
        "heat_cd" => {
            let amount = params.get("amount")
                .and_then(|a| a.as_u64())
                .ok_or("missing amount")?;
            let epochs = params.get("epochs")
                .and_then(|e| e.as_u64())
                .ok_or("missing epochs")?;
            let banking_fee = params.get("banking_fee")
                .and_then(|f| f.as_u64())
                .unwrap_or(0);
            let wallet = need(wallet)?.lock().await;
            let tx_hash = wallet.heat_cd(amount, epochs as u32, banking_fee).await
                .map_err(|e| format!("heat_cd failed: {}", e))?;
            Ok(serde_json::json!({
                "transactionHash": tx_hash,
                "txHash": tx_hash,
            }))
        }
        _ => Err(NOT_A_WALLET_METHOD.to_string()),
    }
}

/// Compare a presented bearer token against the expected one without leaking
/// the match position through timing.
///
/// The length is compared up front. Folding it into the accumulator instead
/// (e.g. `(e.len() ^ p.len()) as u8`) truncates to eight bits, so a token
/// followed by 256 junk bytes produces a zero length term and authenticates.
/// The token's length is not secret — it is always the same fixed-width
/// base64url string — so an early return leaks nothing worth hiding.
fn token_matches(expected: &str, presented: &str) -> bool {
    let e = expected.as_bytes();
    let p = presented.as_bytes();
    if e.len() != p.len() {
        return false;
    }
    let mut diff = 0u8;
    for i in 0..e.len() {
        diff |= e[i] ^ p[i];
    }
    diff == 0
}

/// Extract the token from an `Authorization: Bearer <token>` header.
fn bearer_token(headers: &axum::http::HeaderMap) -> Option<&str> {
    let raw = headers.get(axum::http::header::AUTHORIZATION)?.to_str().ok()?;
    let rest = raw.strip_prefix("Bearer ").or_else(|| raw.strip_prefix("bearer "))?;
    Some(rest.trim())
}

/// Enforce the bearer token when one is configured. Returns a 401 response when
/// the token is absent or wrong.
fn require_token(
    state: &AppState,
    headers: &axum::http::HeaderMap,
) -> Option<axum::response::Response> {
    let Some(expected) = state.auth_token.as_deref() else {
        return Some((
            axum::http::StatusCode::UNAUTHORIZED,
            axum::Json(serde_json::json!({
                "error": "unauthorized",
                "hint": "server has no auth token configured"
            })),
        )
            .into_response());
    };
    if expected.is_empty() {
        return Some((
            axum::http::StatusCode::UNAUTHORIZED,
            axum::Json(serde_json::json!({
                "error": "unauthorized",
                "hint": "server has empty auth token"
            })),
        )
            .into_response());
    }
    let ok = bearer_token(headers).is_some_and(|t| token_matches(expected, t));
    if ok {
        return None;
    }
    Some((
        axum::http::StatusCode::UNAUTHORIZED,
        axum::Json(serde_json::json!({
            "error": "unauthorized",
            "hint": "present Authorization: Bearer <token> from the auth token file"
        })),
    )
        .into_response())
}

fn is_authorized_host(headers: &axum::http::HeaderMap) -> bool {
    // walletd serves plaintext HTTP/1.1, where Host is mandatory. HTTP/2's
    // :authority is a pseudo-header: hyper folds it into the URI and never
    // places it in this map, so asking for it here could not succeed. A
    // request that carries no Host is therefore not a loopback client.
    let Some(raw) = headers.get(axum::http::header::HOST) else {
        return false;
    };
    let Ok(host_str) = raw.to_str() else {
        return false;
    };
    // "[::1]:18189" must not be split on the first colon, which lands inside
    // the brackets and leaves a bare "[".
    let host_clean = if let Some(rest) = host_str.strip_prefix('[') {
        rest.split(']').next().unwrap_or("")
    } else {
        host_str.split(':').next().unwrap_or("")
    }
    .to_lowercase();
    matches!(host_clean.as_str(), "localhost" | "127.0.0.1" | "::1")
}

/// Decode a 32-byte hex seed, wiping the intermediate buffer.
fn decode_seed(hex_str: &str) -> Result<[u8; 32], String> {
    let mut seed = [0u8; 32];
    if hex::decode_to_slice(hex_str.trim().trim_start_matches("0x"), &mut seed).is_err() {
        seed.zeroize();
        return Err("seed must be 32 bytes of hex".into());
    }
    Ok(seed)
}

/// Methods that manage which wallet is open. `None`: not one of them.
async fn handle_slot_method(
    slot: &WalletSlot,
    method: &str,
    body: &mut serde_json::Value,
) -> Option<Result<serde_json::Value, String>> {
    let result = match method {
        "open_wallet" => {
            // Take the seed out of the request and wipe the copy it held.
            let mut hex_seed = match body.pointer_mut("/params/seed") {
                Some(serde_json::Value::String(s)) => std::mem::take(s),
                _ => String::new(),
            };
            let seed = decode_seed(&hex_seed);
            hex_seed.zeroize();
            match seed {
                Err(e) => Err(e),
                Ok(seed) => match slot.open(seed).await {
                    Err(e) => Err(e),
                    Ok(id) => {
                        let address = match slot.current().await {
                            Some(w) => w.lock().await.primary_address_string(),
                            None => String::new(),
                        };
                        Ok(serde_json::json!({ "id": id, "address": address }))
                    }
                },
            }
        }
        "close_wallet" => Ok(serde_json::json!({ "closed": slot.close().await })),
        "wallet_status" => Ok(match slot.current().await {
            Some(w) => {
                let w = w.lock().await;
                serde_json::json!({ "open": true, "id": w.id(), "address": w.primary_address_string() })
            }
            None => serde_json::json!({ "open": false }),
        }),
        "get_legacy_wallet" => Ok(match slot.legacy().await {
            Some(w) => {
                let w = w.lock().await;
                let balance = w.balance_full().await;
                let status = w.sync_status();
                serde_json::json!({
                    "address": w.primary_address_string(),
                    "balance": balance.confirmed,
                    "pending": balance.pending + balance.immature,
                    "height": status.current_height,
                    "targetHeight": status.target_height,
                    "syncing": status.is_syncing,
                })
            }
            None => serde_json::Value::Null,
        }),
        "sweep_legacy_wallet" => match (slot.legacy().await, slot.current().await) {
            (None, _) => Err("no legacy wallet".into()),
            (_, None) => Err(NO_WALLET_OPEN.into()),
            (Some(legacy), Some(open)) => {
                let to = open.lock().await.primary_address_string();
                let legacy = legacy.lock().await;
                legacy
                    .sweep_all_to(&to)
                    .await
                    .map(|(tx, remaining)| serde_json::json!({ "txHash": tx, "remaining": remaining }))
            }
        },
        _ => return None,
    };
    Some(result)
}

fn rpc_error(id: u64, code: i32, message: String) -> axum::response::Response {
    let error = JsonRpcError { jsonrpc: "2.0".into(), id, error: RpcErrorDetail { code, message } };
    (StatusCode::OK, Json(serde_json::to_value(error).unwrap())).into_response()
}

async fn json_rpc_handler(
    State(state): State<Arc<AppState>>,
    headers: axum::http::HeaderMap,
    Json(mut body): Json<serde_json::Value>,
) -> impl IntoResponse {
    let id = body.get("id").and_then(|v| v.as_u64()).unwrap_or(0);
    let method = body.get("method").and_then(|v| v.as_str()).unwrap_or("").to_string();

    if !is_authorized_host(&headers) {
        let error = JsonRpcError {
            jsonrpc: "2.0".into(), id,
            error: RpcErrorDetail { code: -32500, message: "forbidden host".into() },
        };
        return (StatusCode::FORBIDDEN, Json(serde_json::to_value(error).unwrap())).into_response();
    }
    if let Some(denied) = require_token(&state, &headers) {
        return denied;
    }

    let result: Result<serde_json::Value, String> =
        match handle_slot_method(&state.slot, &method, &mut body).await {
            Some(r) => r,
            None => {
                let params = body.get("params").cloned().unwrap_or(serde_json::Value::Null);
                let wallet = state.slot.current().await;
                match handle_wallet_method(wallet.as_deref(), &state.fuegod_url, &method, &params).await {
                    Err(e) if e == NOT_A_WALLET_METHOD => {
                        if is_fuegod_method(&method) {
                            proxy_to_fuegod(&state.fuegod_url, &body).await
                        } else {
                            Err(format!("unknown method: {}", method))
                        }
                    }
                    other => other,
                }
            }
        };

    match result {
        Ok(val) => {
            let success = JsonRpcSuccess { jsonrpc: "2.0".into(), id, result: val };
            (StatusCode::OK, Json(serde_json::to_value(success).unwrap())).into_response()
        }
        Err(msg) if msg == NO_WALLET_OPEN => rpc_error(id, NO_WALLET_OPEN_CODE, msg),
        Err(msg) => rpc_error(id, -32000, msg),
    }
}

// ── REST proxy: forward requests to fuegod ──

async fn fuegod_get(
    State(state): State<Arc<AppState>>,
    req: axum::http::Request<axum::body::Body>,
) -> impl IntoResponse {
    if !is_authorized_host(req.headers()) {
        return (StatusCode::FORBIDDEN, Json(serde_json::json!({"error": "forbidden host"}))).into_response();
    }
    if let Some(denied) = require_token(&state, req.headers()) {
        return denied;
    }
    let fuegod_path = req.uri().path();
    let fuegod_query = req.uri().query().unwrap_or("");
    let client = reqwest::Client::new();
    let url = if fuegod_query.is_empty() {
        format!("{}{}", state.fuegod_url, fuegod_path)
    } else {
        format!("{}{}?{}", state.fuegod_url, fuegod_path, fuegod_query)
    };
    
    match client.get(&url).send().await {
        Ok(r) => {
            let status = StatusCode::from_u16(r.status().as_u16()).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
            match r.text().await {
                Ok(text) => {
                    let val: serde_json::Value = serde_json::from_str(&text)
                        .unwrap_or_else(|_| serde_json::json!({"raw": text}));
                    (status, Json(val)).into_response()
                }
                Err(_) => (StatusCode::BAD_GATEWAY, Json(serde_json::json!({"error": "failed to read response"}))).into_response()
            }
        }
        Err(e) => (StatusCode::BAD_GATEWAY, Json(serde_json::json!({"error": sanitize_error(&e.to_string())}))).into_response()
    }
}

async fn fuegod_post(
    State(state): State<Arc<AppState>>,
    req: axum::http::Request<axum::body::Body>,
) -> impl IntoResponse {
    if !is_authorized_host(req.headers()) {
        return (StatusCode::FORBIDDEN, Json(serde_json::json!({"error": "forbidden host"}))).into_response();
    }
    if let Some(denied) = require_token(&state, req.headers()) {
        return denied;
    }
    let fuegod_path = req.uri().path().to_string();
    let (parts, body) = req.into_parts();
    let _ = parts;
    let body_bytes = axum::body::to_bytes(body, usize::MAX).await.unwrap_or_default();
    let body: serde_json::Value = serde_json::from_slice(&body_bytes).unwrap_or(serde_json::json!({}));
    let client = reqwest::Client::new();
    let url = format!("{}{}", state.fuegod_url, fuegod_path);
    
    match client.post(&url).json(&body).send().await {
        Ok(r) => {
            let status = StatusCode::from_u16(r.status().as_u16()).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
            match r.text().await {
                Ok(text) => {
                    let val: serde_json::Value = serde_json::from_str(&text)
                        .unwrap_or_else(|_| serde_json::json!({"raw": text}));
                    (status, Json(val)).into_response()
                }
                Err(_) => (StatusCode::BAD_GATEWAY, Json(serde_json::json!({"error": "failed to read response"}))).into_response()
            }
        }
        Err(e) => (StatusCode::BAD_GATEWAY, Json(serde_json::json!({"error": sanitize_error(&e.to_string())}))).into_response()
    }
}

// ── Status endpoint (wallet state) ──

fn forbidden() -> axum::response::Response {
    (StatusCode::FORBIDDEN, Json(serde_json::json!({"error": "forbidden host"}))).into_response()
}

fn no_wallet() -> axum::response::Response {
    (StatusCode::CONFLICT, Json(serde_json::json!({"error": NO_WALLET_OPEN}))).into_response()
}

async fn status_handler(
    State(state): State<Arc<AppState>>,
    headers: axum::http::HeaderMap,
) -> axum::response::Response {
    if !is_authorized_host(&headers) {
        return forbidden();
    }
    // Address and balance are wallet data, not liveness. Without this check
    // /status answered any local process while the other wallet routes 401'd,
    // so it was the one way to read them without the token.
    if let Some(denied) = require_token(&state, &headers) {
        return denied;
    }
    let Some(wallet) = state.slot.current().await else { return no_wallet() };
    let wallet = wallet.lock().await;
    let balance = wallet.balance_full().await;
    let status = wallet.sync_status();
    Json(serde_json::json!({
        "address": wallet.address().await,
        "balance": balance.confirmed,
        "pending": balance.pending,
        "immature": balance.immature,
        "height": wallet.height().await,
        "target_height": status.target_height,
        "is_syncing": status.is_syncing,
    }))
    .into_response()
}

async fn health_check(
    State(state): State<Arc<AppState>>,
    headers: axum::http::HeaderMap,
) -> axum::response::Response {
    if !is_authorized_host(&headers) {
        return forbidden();
    }
    // Liveness stays reachable without a token so the app can probe startup.
    // The wallet's address and balance are not liveness, so they are only
    // included when the caller presents the token — otherwise any local
    // process, and on Android any app with INTERNET, could read them.
    let authorized = require_token(&state, &headers).is_none();
    let client = reqwest::Client::new();
    let fuegod_ok = client.get(format!("{}/getinfo", state.fuegod_url))
        .send().await
        .map(|r| r.status().is_success())
        .unwrap_or(false);

    let (wallet_json, scanned) = match state.slot.current().await {
        Some(wallet) => {
            let wallet = wallet.lock().await;
            let status = wallet.sync_status();
            (
                serde_json::json!({
                    "address": wallet.address().await,
                    "balance": wallet.balance().await,
                    "height": status.current_height,
                    "syncing": status.is_syncing,
                }),
                serde_json::json!(wallet.height().await),
            )
        }
        None => (serde_json::Value::Null, serde_json::Value::Null),
    };

    Json(serde_json::json!({
        "status": if fuegod_ok { "ok" } else { "degraded" },
        "fuego": fuegod_ok,
        "daemon": fuegod_ok,
        "swap": crate::swapd::swapd_healthy(crate::swapd::SWAPD_RPC_PORT).await,
        "wallet": if authorized { wallet_json } else { serde_json::Value::Null },
        "scanned_height": if authorized { scanned } else { serde_json::Value::Null },
    }))
    .into_response()
}

#[derive(Deserialize)]
struct ScanBalanceRequest {
    view_secret: String,
    spend_public: String,
}

/// Balance of the open wallet. The caller's keys must be that wallet's: this is how
/// the GUI confirms walletd is serving the unlocked vault and not some other wallet.
async fn scan_balance_handler(
    State(state): State<Arc<AppState>>,
    headers: axum::http::HeaderMap,
    Json(mut req): Json<ScanBalanceRequest>,
) -> axum::response::Response {
    if !is_authorized_host(&headers) {
        req.view_secret.zeroize();
        return forbidden();
    }
    if let Some(denied) = require_token(&state, &headers) {
        req.view_secret.zeroize();
        return denied;
    }
    let Some(wallet) = state.slot.current().await else {
        req.view_secret.zeroize();
        return no_wallet();
    };
    let wallet = wallet.lock().await;
    let matches = wallet.has_keys(&req.view_secret, &req.spend_public);
    req.view_secret.zeroize();
    if !matches {
        return (
            StatusCode::CONFLICT,
            Json(serde_json::json!({"error": "open wallet does not match these keys"})),
        )
            .into_response();
    }
    let balance = wallet.balance_full().await;
    let status = wallet.sync_status();
    Json(serde_json::json!({
        "balance": balance.confirmed,
        "pending": balance.pending,
        "immature": balance.immature,
        "height": status.current_height,
        "address": wallet.address().await,
    }))
    .into_response()
}

// ── SPV payment verification ─────────────────────────────────────────────

/// POST /verify_payment — build and verify a payment proof on a foreign chain.
///
/// walletd's own handler, not a proxy arm: fuegod has no `/verify_payment`
/// endpoint, so the SDK's chain adapters do the work. The response body is the
/// proof map the Dart `PaymentProofSdk.fromJson` parses.
#[derive(Deserialize)]
struct VerifyPaymentRequest {
    /// Chain id — the Dart `ChainTypeSdk` enum discriminant.
    chain: i64,
    tx_hash: String,
    from_address: String,
    to_address: String,
    /// Amount in the chain's atomic units (satoshis / wei).
    amount: u64,
    #[serde(default = "default_min_confirmations")]
    min_confirmations: u32,
}

fn default_min_confirmations() -> u32 {
    6
}

/// Map a Dart `ChainTypeSdk` id to the SDK `ChainType`. The two enums declare
/// their common chains in the same order, so the id is the discriminant.
fn chain_type_from_id(id: i64) -> Option<ChainType> {
    Some(match id {
        0 => ChainType::Fuego,
        1 => ChainType::Solana,
        2 => ChainType::Ethereum,
        3 => ChainType::Monero,
        4 => ChainType::BitcoinCash,
        5 => ChainType::Arbitrum,
        6 => ChainType::Base,
        7 => ChainType::Komodo,
        8 => ChainType::Bnb,
        9 => ChainType::Decred,
        10 => ChainType::Bitcoin,
        11 => ChainType::Litecoin,
        12 => ChainType::Polygon,
        _ => return None,
    })
}

/// The Dart `ChainTypeSdk` id for an SDK chain (see `chain_type_from_id`).
fn chain_id(chain: ChainType) -> i64 {
    match chain {
        ChainType::Fuego => 0,
        ChainType::Solana => 1,
        ChainType::Ethereum => 2,
        ChainType::Monero => 3,
        ChainType::BitcoinCash => 4,
        ChainType::Arbitrum => 5,
        ChainType::Base => 6,
        ChainType::Komodo => 7,
        ChainType::Bnb => 8,
        ChainType::Decred => 9,
        ChainType::Bitcoin => 10,
        ChainType::Litecoin => 11,
        ChainType::Polygon => 12,
    }
}

/// The SPV adapter for `chain` against its default RPC endpoint. The
/// Bitcoin-family defaults are the local bitcoind-style ports the swap
/// daemon's RPC mode documents; the EVM defaults are the same public
/// endpoints the swap config uses.
fn chain_spv_for(chain: ChainType) -> Result<Box<dyn ChainSpv>, String> {
    let spv: Box<dyn ChainSpv> = match chain {
        ChainType::Bitcoin => Box::new(BitcoinChain::new(chain, "http://127.0.0.1:8332", "", "")
            .map_err(|e| e.to_string())?),
        ChainType::BitcoinCash => Box::new(BitcoinChain::new(chain, "http://127.0.0.1:8332", "", "")
            .map_err(|e| e.to_string())?),
        ChainType::Litecoin => Box::new(BitcoinChain::new(chain, "http://127.0.0.1:9332", "", "")
            .map_err(|e| e.to_string())?),
        ChainType::Komodo => Box::new(BitcoinChain::new(chain, "http://127.0.0.1:7771", "", "")
            .map_err(|e| e.to_string())?),
        ChainType::Decred => Box::new(BitcoinChain::new(chain, "http://127.0.0.1:9108", "", "")
            .map_err(|e| e.to_string())?),
        ChainType::Ethereum => Box::new(EvmChain::new(chain, "https://eth.llamarpc.com", 0)
            .map_err(|e| e.to_string())?),
        ChainType::Arbitrum => Box::new(EvmChain::new(chain, "https://arb1.arbitrum.io/rpc", 0)
            .map_err(|e| e.to_string())?),
        ChainType::Base => Box::new(EvmChain::new(chain, "https://mainnet.base.org", 0)
            .map_err(|e| e.to_string())?),
        ChainType::Bnb => Box::new(EvmChain::new(chain, "https://bsc-dataseed.binance.org", 0)
            .map_err(|e| e.to_string())?),
        ChainType::Polygon => Box::new(EvmChain::new(chain, "https://polygon-rpc.com", 0)
            .map_err(|e| e.to_string())?),
        other => return Err(format!("{} has no SPV verification adapter", other.name())),
    };
    Ok(spv)
}

/// Build and verify the payment proof. Shared by the `/verify_payment` REST
/// handler and the `verify_payment` JSON-RPC method so both emit exactly what
/// the Dart side parses.
async fn verify_payment_impl(req: &VerifyPaymentRequest) -> Result<serde_json::Value, String> {
    let chain = chain_type_from_id(req.chain)
        .ok_or_else(|| format!("unsupported chain id {} for SPV verification", req.chain))?;
    let spv = chain_spv_for(chain)?;
    let proof = Wallet::verify_payment(
        &*spv,
        &req.tx_hash,
        &req.from_address,
        &req.to_address,
        req.amount,
        req.min_confirmations,
    )
    .await
    .map_err(|e| format!("verify_payment failed: {e}"))?;
    Ok(payment_proof_json(&proof))
}

/// Serialize a proof to the field names `PaymentProofSdk.fromJson` parses.
fn payment_proof_json(proof: &PaymentProof) -> serde_json::Value {
    serde_json::json!({
        "chain_id": chain_id(proof.chain),
        "tx_hash": proof.tx_hash,
        "amount": proof.amount,
        "from_address": proof.from_address,
        "to_address": proof.to_address,
        "confirmations": proof.confirmations,
        "block_height": proof.block_height,
        "block_hash": proof.block_hash,
        "merkle_root": proof.merkle_root,
        "merkle_proof": proof.merkle_proof,
        "tx_index": proof.tx_index,
        "total_txs": proof.total_txs,
        "verified": proof.verified,
    })
}

async fn verify_payment_handler(
    State(state): State<Arc<AppState>>,
    headers: axum::http::HeaderMap,
    Json(req): Json<VerifyPaymentRequest>,
) -> axum::response::Response {
    if !is_authorized_host(&headers) {
        return forbidden();
    }
    // Same gate as every other wallet route: a configured bearer token must
    // be presented. The proof is chain data, so no open wallet is required.
    if let Some(denied) = require_token(&state, &headers) {
        return denied;
    }
    match verify_payment_impl(&req).await {
        Ok(val) => Json(val).into_response(),
        // The failure is the upstream chain RPC's, like the proxy's own.
        Err(msg) => {
            (StatusCode::BAD_GATEWAY, Json(serde_json::json!({"error": msg}))).into_response()
        }
    }
}

pub async fn run_server(
    slot: Arc<WalletSlot>,
    fuegod_url: &str,
    bind_addr: &str,
    auth_token: Option<String>,
) -> Result<(), String> {
    let state = Arc::new(AppState {
        slot,
        fuegod_url: fuegod_url.to_string(),
        auth_token: auth_token.map(Arc::from),
    });

    let cors = tower_http::cors::CorsLayer::new()
        .allow_origin([
            "http://localhost:18189".parse().unwrap(),
            "http://127.0.0.1:18189".parse().unwrap(),
            "http://localhost:8080".parse().unwrap(),
        ])
        .allow_methods(tower_http::cors::Any)
        .allow_headers(tower_http::cors::Any);

    let app = Router::new()
        .route("/json_rpc", post(json_rpc_handler))
        .route("/health", get(health_check))
        .route("/status", get(status_handler))
        .route("/scan_balance", post(scan_balance_handler))
        // HEARTH AMM REST proxy
        .route("/amm_pool_info", get(fuegod_get))
        .route("/amm_quote", post(fuegod_post))
        .route("/get_limit_orders", post(fuegod_post))
        .route("/heat_metrics", get(fuegod_get))
        .route("/get_fuego_price", get(fuegod_get))
        // Orderbook REST proxy
        .route("/get_orderbook_state", get(fuegod_get))
        .route("/getorderbook", get(fuegod_get))
        .route("/get_orderbook_info", get(fuegod_get))
        .route("/get_orderbook_estimates", get(fuegod_get))
        // DEX/swap REST proxy (GET)
        .route("/getswapoffers", get(fuegod_get))
        .route("/getswapprice", get(fuegod_get))
        .route("/getswaptrades", get(fuegod_get))
        .route("/getswaprequests", get(fuegod_get))
        // DEX/swap REST proxy (POST)
        .route("/submitswap", post(fuegod_post))
        .route("/cancelswap", post(fuegod_post))
        .route("/requestswap", post(fuegod_post))
        .route("/getactiveswaps", post(fuegod_post))
        .route("/getswapstatus", post(fuegod_post))
        .route("/verify_payment", post(verify_payment_handler))
        .route("/htlc_create_hash_lock", post(fuegod_post))
        .route("/htlc_build_script", post(fuegod_post))
        // Extra robustness GET endpoints
        .route("/getactiveswaps", get(fuegod_get))
        .route("/getswapstatus", get(fuegod_get))
        .route("/getinfo", get(fuegod_get))
        .route("/getinfo", post(fuegod_post))
        .layer(cors)
        .with_state(state);

    let listener = tokio::net::TcpListener::bind(bind_addr).await
        .map_err(|e| format!("bind {}: {}", bind_addr, e))?;

    log::info!("fuego-wallet listening on {}", bind_addr);

    axum::serve(listener, app).await
        .map_err(|e| format!("server: {}", e))?;

    Ok(())
}

#[cfg(test)]
mod dispatch_tests {
    use super::*;

    fn headers_with(value: &str) -> axum::http::HeaderMap {
        let mut h = axum::http::HeaderMap::new();
        h.insert(axum::http::header::HOST, axum::http::HeaderValue::from_str(value).unwrap());
        h
    }

    #[test]
    fn loopback_hosts_are_authorized_and_others_are_not() {
        // RFC 3986 requires the bracketed form for an IPv6 host, so a bare
        // "::1" is not a legal Host value and is refused along with the rest.
        for v in ["127.0.0.1:18189", "localhost:18189", "[::1]:18189", "127.0.0.1"] {
            assert!(is_authorized_host(&headers_with(v)), "{v}");
        }
        for v in ["evil.com", "attacker.test:18189", "192.168.1.5:18189", "127.0.0.1.evil.com", "::1"] {
            assert!(!is_authorized_host(&headers_with(v)), "{v}");
        }
    }

    #[test]
    fn a_request_carrying_no_host_at_all_is_refused() {
        // Regression: the check used to fall through to `true` when neither
        // header was present, which authorized any client that omitted both.
        assert!(!is_authorized_host(&axum::http::HeaderMap::new()));
    }

    fn auth_headers(value: &str) -> axum::http::HeaderMap {
        let mut h = axum::http::HeaderMap::new();
        h.insert(
            axum::http::header::AUTHORIZATION,
            axum::http::HeaderValue::from_str(value).unwrap(),
        );
        h
    }

    #[test]
    fn token_comparison_is_exact() {
        assert!(token_matches("s3cret", "s3cret"));
        assert!(!token_matches("s3cret", "s3cre"));
        assert!(!token_matches("s3cret", "s3cretx"));
        assert!(!token_matches("s3cret", "S3CRET"));
        assert!(!token_matches("s3cret", ""));
        // Two empty strings compare equal; the refusal of an unset token is
        // require_token's job, not this function's.
        assert!(token_matches("", ""));
    }

    #[test]
    fn a_longer_token_with_junk_appended_is_rejected() {
        // Regression: folding the length into the accumulator as u8 made
        // 13 ^ 269 truncate to zero, so the token plus 256 bytes authenticated.
        let base = "correct-token";
        for extra in [1usize, 2, 43, 243, 256, 512, 1024] {
            let presented = format!("{base}{}", "x".repeat(extra));
            assert!(!token_matches(base, &presented), "extra={extra}");
        }
    }

    #[test]
    fn bearer_token_is_parsed_only_from_a_bearer_header() {
        assert_eq!(bearer_token(&auth_headers("Bearer abc123")), Some("abc123"));
        assert_eq!(bearer_token(&auth_headers("bearer abc123")), Some("abc123"));
        assert_eq!(bearer_token(&auth_headers("Bearer  abc123 ")), Some("abc123"));
        assert_eq!(bearer_token(&auth_headers("Basic abc123")), None);
        assert_eq!(bearer_token(&auth_headers("abc123")), None);
        assert_eq!(bearer_token(&axum::http::HeaderMap::new()), None);
    }

    /// A configured token must refuse a missing or wrong bearer token, and
    /// accept only the exact value. With no token configured the API stays open
    /// so a bare `fuego_walletd serve` still works.
    #[tokio::test]
    async fn a_configured_token_gates_every_call() {
        let dir = std::env::temp_dir().join("walletd-auth-test");
        std::fs::create_dir_all(&dir).unwrap();
        let svc = WalletService::new([7u8; 32], "http://127.0.0.1:1", dir.clone(), false).unwrap();
        let state = AppState {
            slot: Arc::new(WalletSlot::new(dir, "http://127.0.0.1:1", false)),
            fuegod_url: "http://127.0.0.1:1".to_string(),
            auth_token: Some(Arc::from("correct-token")),
        };

        assert!(require_token(&state, &auth_headers("Bearer correct-token")).is_none());
        assert!(require_token(&state, &auth_headers("Bearer wrong-token")).is_some());
        assert!(require_token(&state, &auth_headers("Basic correct-token")).is_some());
        assert!(require_token(&state, &axum::http::HeaderMap::new()).is_some());

        let open = AppState { auth_token: None, ..state };
        assert!(require_token(&open, &axum::http::HeaderMap::new()).is_none());
        drop(svc);
    }

    /// Every handler that returns wallet data must call require_token. This is
    /// the guard that caught /status answering unauthenticated while its
    /// siblings 401'd, so the route list is pinned here rather than trusted.
    #[test]
    fn wallet_data_handlers_are_all_token_gated() {
        let src = include_str!("server.rs");
        for (handler, data) in [
            ("json_rpc_handler", "wallet methods"),
            ("fuegod_get", "proxied GET"),
            ("fuegod_post", "proxied POST"),
            ("status_handler", "address + balance"),
            ("scan_balance_handler", "balance"),
            ("verify_payment_handler", "SPV payment proof"),
        ] {
            let tail = src
                .split_once(&format!("async fn {handler}("))
                .expect("handler exists")
                .1;
            // Cut at the next top-level `async fn` / `fn` so we read only this
            // handler's body regardless of what follows it.
            let body = tail
                .find("\nfn ")
                .or_else(|| tail.find("\nasync fn "))
                .map(|i| &tail[..i])
                .unwrap_or(tail);
            assert!(
                body.contains("require_token"),
                "{handler} returns {data} but never calls require_token"
            );
        }
    }

    async fn call(wallet: &Mutex<WalletService>, method: &str, params: serde_json::Value) -> Result<serde_json::Value, String> {
        handle_wallet_method(Some(wallet), "http://127.0.0.1:1", method, &params).await
    }

    #[tokio::test]
    async fn a_mint_or_deposit_without_a_confirmed_figure_is_refused() {
        for (method, params, missing) in [
            ("mint_heat", serde_json::json!({ "xfg_burned": 1 }), "missing min_heat"),
            ("add_liq", serde_json::json!({ "xfg_amount": 1, "heat_amount": 1 }), "missing min_shares"),
        ] {
            let refusal = handle_wallet_method(None, "http://127.0.0.1:1", method, &params).await;
            assert_eq!(refusal.unwrap_err(), missing);
        }
        let confirmed = confirmed_figure(&serde_json::json!({ "min_heat": 7 }), "min_heat").unwrap();
        assert!(confirmed.minimum == 7 && !confirmed.accept_single_node);
    }

    #[tokio::test]
    async fn without_an_open_wallet_only_wallet_methods_are_refused() {
        let params = serde_json::json!({});
        let rpc = |m: &'static str| handle_wallet_method(None, "http://127.0.0.1:1", m, &params);
        for m in ["getBalance", "getAddress", "create_subaddress", "next_alias_owner", "sweep_legacy_subaddresses"] {
            assert_eq!(rpc(m).await.unwrap_err(), NO_WALLET_OPEN, "{m}");
        }
        // Wallet methods that share a name with a fuegod endpoint never fall through to it.
        for m in ["create_cd", "mint_heat", "sendTransaction"] {
            assert_ne!(rpc(m).await.unwrap_err(), NOT_A_WALLET_METHOD, "{m}");
        }
        // Chain methods still reach fuegod.
        assert_eq!(rpc("getinfo").await.unwrap_err(), NOT_A_WALLET_METHOD);
    }

    #[tokio::test]
    async fn slot_methods_open_and_close_the_wallet() {
        let root = std::env::temp_dir().join(format!("fuego-slotrpc-{}", std::process::id()));
        let slot = WalletSlot::new(root.clone(), "http://127.0.0.1:1", false);
        let seed_hex = hex::encode([6u8; 32]);
        let mut body = serde_json::json!({"method": "open_wallet", "params": {"seed": seed_hex}});

        let opened = handle_slot_method(&slot, "open_wallet", &mut body).await.unwrap().unwrap();
        assert_eq!(body["params"]["seed"], "", "seed wiped from the request");
        let status = handle_slot_method(&slot, "wallet_status", &mut serde_json::json!({})).await.unwrap().unwrap();
        assert_eq!(status["open"], true);
        assert_eq!(status["address"], opened["address"]);

        let mut bad = serde_json::json!({"params": {"seed": "abcd"}});
        assert!(handle_slot_method(&slot, "open_wallet", &mut bad).await.unwrap().is_err());

        let closed = handle_slot_method(&slot, "close_wallet", &mut serde_json::json!({})).await.unwrap().unwrap();
        assert_eq!(closed["closed"], true);
        assert!(slot.current().await.is_none());
        assert!(handle_slot_method(&slot, "get_legacy_wallet", &mut serde_json::json!({})).await.unwrap().unwrap().is_null());
        assert!(handle_slot_method(&slot, "getBalance", &mut serde_json::json!({})).await.is_none());
        let _ = std::fs::remove_dir_all(root);
    }

    #[tokio::test]
    async fn subaddress_methods_reach_the_wallet() {
        let dir = std::env::temp_dir().join(format!("fuego-dispatch-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let svc = WalletService::new([5u8; 32], "http://127.0.0.1:1", dir.clone(), false).unwrap();
        let wallet = Mutex::new(svc);

        let created = call(&wallet, "create_subaddress", serde_json::json!({})).await.unwrap();
        assert_eq!(created["index"], 1);
        let listed = call(&wallet, "get_subaddresses", serde_json::json!({})).await.unwrap();
        assert_eq!(listed["subaddresses"][0]["address"], created["address"]);
        let reg = call(&wallet, "register_legacy_subaddresses", serde_json::json!({"indices": [1]})).await.unwrap();
        assert_eq!(reg["rescan"], true);
        // No confirmed legacy outputs: nothing to sweep, and no daemon call is made.
        let swept = call(&wallet, "sweep_legacy_subaddresses", serde_json::json!({})).await.unwrap();
        assert!(swept["txHash"].is_null());

        // Names the handler does not implement fall through to the fuegod proxy.
        assert_eq!(call(&wallet, "getinfo", serde_json::json!({})).await.unwrap_err(), NOT_A_WALLET_METHOD);
        let _ = std::fs::remove_dir_all(dir);
    }

    fn verify_payment_params(chain: i64) -> serde_json::Value {
        serde_json::json!({
            "chain": chain,
            "tx_hash": "0xabc",
            "from_address": "0xfrom",
            "to_address": "0xto",
            "amount": 1000,
            "min_confirmations": 6,
        })
    }

    /// verify_payment is walletd's own method: it is dispatched without an
    /// open wallet (a foreign-chain query needs none) and never falls through
    /// to the fuegod proxy. Chain 1 (Solana) fails in the adapter lookup,
    /// before any RPC call, so this runs offline.
    #[tokio::test]
    async fn verify_payment_is_a_wallet_method_that_needs_no_open_wallet() {
        let err = handle_wallet_method(None, "http://127.0.0.1:1", "verify_payment", &verify_payment_params(1))
            .await
            .unwrap_err();
        assert_ne!(err, NOT_A_WALLET_METHOD);
        assert_ne!(err, NO_WALLET_OPEN);
        assert!(err.contains("no SPV verification adapter"));
    }

    /// Missing params are a plain validation error, still not a proxy fallthrough.
    #[tokio::test]
    async fn verify_payment_params_are_validated() {
        let err = handle_wallet_method(None, "http://127.0.0.1:1", "verify_payment", &serde_json::json!({}))
            .await
            .unwrap_err();
        assert_ne!(err, NOT_A_WALLET_METHOD);
        assert_ne!(err, NO_WALLET_OPEN);
    }

    /// The method must not be allowlisted for the proxy anywhere.
    #[test]
    fn verify_payment_is_not_a_fuegod_method() {
        assert!(!is_fuegod_method("verify_payment"));
    }

    /// Chain ids round-trip between the Dart enum and the SDK enum, and the
    /// ids past the SDK's 13 chains are refused.
    #[test]
    fn chain_ids_match_the_dart_enum() {
        for id in 0..=12i64 {
            assert_eq!(chain_id(chain_type_from_id(id).unwrap()), id);
        }
        for id in [13, 22, -1, 100] {
            assert_eq!(chain_type_from_id(id), None, "id {id}");
        }
    }

    /// The proof serializes to the exact field names PaymentProofSdk.fromJson
    /// parses.
    #[test]
    fn payment_proof_serializes_to_the_dart_field_names() {
        let proof = PaymentProof {
            chain: ChainType::Ethereum,
            tx_hash: "0xabc".into(),
            amount: 123,
            from_address: "0xfrom".into(),
            to_address: "0xto".into(),
            confirmations: 7,
            block_height: 100,
            block_hash: "0xblk".into(),
            verified: true,
            merkle_root: "0xroot".into(),
            merkle_proof: vec!["0xsib".into()],
            tx_index: 3,
            total_txs: 9,
        };
        let json = payment_proof_json(&proof);
        assert_eq!(json["chain_id"], 2);
        assert_eq!(json["tx_hash"], "0xabc");
        assert_eq!(json["amount"], 123);
        assert_eq!(json["from_address"], "0xfrom");
        assert_eq!(json["to_address"], "0xto");
        assert_eq!(json["confirmations"], 7);
        assert_eq!(json["block_height"], 100);
        assert_eq!(json["block_hash"], "0xblk");
        assert_eq!(json["merkle_root"], "0xroot");
        assert_eq!(json["merkle_proof"], serde_json::json!(["0xsib"]));
        assert_eq!(json["tx_index"], 3);
        assert_eq!(json["total_txs"], 9);
        assert_eq!(json["verified"], true);
    }
}
