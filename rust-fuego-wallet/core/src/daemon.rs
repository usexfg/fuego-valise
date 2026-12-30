use reqwest::Client;
use serde::{Deserialize, Serialize};

use crate::node_link::NodeLink;

#[derive(Clone)]
pub struct DaemonClient {
    pub node: NodeLink,
    client: Client,
    max_reply_bytes: usize,
}

/// For the status line, which callers without a token can read: no address in it.
fn why_no_answer(e: reqwest::Error) -> String {
    if e.is_timeout() {
        "it did not answer in time".into()
    } else if e.is_connect() {
        "no connection to it".into()
    } else {
        e.without_url().to_string()
    }
}

/// Largest reply read from a node asked only for a pool or price figure.
const CROSS_CHECK_REPLY_BYTES: usize = 64 * 1024;

#[derive(Debug, Deserialize)]
pub struct DaemonInfo {
    pub height: u64,
    pub difficulty: u64,
    pub tx_count: u64,
    pub tx_pool_size: u64,
    pub incoming_connections_count: u64,
    pub outgoing_connections_count: u64,
    pub last_block_timestamp: u64,
    pub last_block_reward: u64,
    pub top_block_hash: String,
    #[serde(default)]
    pub fee_address: String,
    #[serde(default)]
    pub block_major_version: u8,
    #[serde(default)]
    pub last_known_block_index: u64,
    #[serde(default)]
    pub network: String,
    pub status: String,
    pub version: String,
}

#[derive(Debug, PartialEq)]
pub struct AmmQuote {
    pub expected_output: u64,
    pub price_impact_bps: u64,
    pub fee: u64,
    pub mint_output: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct LimitOrder {
    pub order_id: [u8; 32],
    pub address_hash: [u8; 32],
    pub side: u8,
    pub amount: u64,
    pub proceeds_xfg: u64,
    pub proceeds_heat: u64,
    pub target_price: u64,
    pub expiration: u64,
    /// False once cancelled, expired or withdrawn; fuegod does not say which.
    pub resting: bool,
}

impl LimitOrder {
    fn from_reply(val: &serde_json::Value) -> Result<Self, String> {
        Ok(Self {
            order_id: required_hash(val, "order_id")?,
            address_hash: required_hash(val, "address_hash")?,
            side: u8::try_from(required_u64(val, "side")?).map_err(|_| "bad side")?,
            amount: required_u64(val, "amount")?,
            proceeds_xfg: required_u64(val, "proceeds_xfg")?,
            proceeds_heat: required_u64(val, "proceeds_heat")?,
            target_price: required_u64(val, "target_price")?,
            expiration: required_u64(val, "expiration")?,
            resting: !val
                .get("withdrawn")
                .and_then(|v| v.as_bool())
                .ok_or("daemon reply has no withdrawn")?,
        })
    }
}

fn required_hash(val: &serde_json::Value, field: &str) -> Result<[u8; 32], String> {
    val.get(field)
        .and_then(|v| v.as_str())
        .and_then(|s| hex::decode(s).ok())
        .and_then(|b| b.try_into().ok())
        .ok_or_else(|| format!("daemon reply has no {}", field))
}

#[derive(Debug, PartialEq)]
pub struct CdYield {
    pub estimated_interest: u64,
    /// The estimate capped by the pools; consensus rejects a larger claim.
    pub claimable_interest: u64,
}

fn required_u64(val: &serde_json::Value, field: &str) -> Result<u64, String> {
    val.get(field)
        .and_then(|v| v.as_u64())
        .ok_or_else(|| format!("daemon reply has no {}", field))
}

#[derive(Debug, Serialize)]
struct JsonRpcRequest {
    jsonrpc: String,
    id: String,
    method: String,
    params: serde_json::Value,
}

#[derive(Debug, Deserialize)]
struct JsonRpcResponse<T> {
    result: Option<T>,
    error: Option<JsonRpcError>,
}

#[derive(Debug, Deserialize)]
struct JsonRpcError {
    message: String,
}

impl DaemonClient {
    pub fn new(node: impl Into<NodeLink>) -> Self {
        let client = Client::builder()
            .connect_timeout(std::time::Duration::from_secs(10))
            .timeout(std::time::Duration::from_secs(60))
            .build()
            .expect("build reqwest client");
        Self {
            node: node.into(),
            client,
            max_reply_bytes: usize::MAX,
        }
    }

    /// A client for a node trusted with nothing: it cannot redirect the request to
    /// another host, and its reply is cut off past a small size.
    pub fn for_cross_check(base_url: &str) -> Self {
        let client = Client::builder()
            .timeout(std::time::Duration::from_secs(5))
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .expect("build reqwest client");
        Self {
            node: base_url.into(),
            client,
            max_reply_bytes: CROSS_CHECK_REPLY_BYTES,
        }
    }

    async fn read_json<T: serde::de::DeserializeOwned>(
        &self,
        mut resp: reqwest::Response,
    ) -> Result<T, String> {
        let mut body = Vec::new();
        while let Some(chunk) = resp.chunk().await.map_err(|e| format!("HTTP: {}", e))? {
            if body.len() + chunk.len() > self.max_reply_bytes {
                return Err("daemon reply is too large".into());
            }
            body.extend_from_slice(&chunk);
        }
        serde_json::from_slice(&body).map_err(|e| format!("JSON: {}", e))
    }

    pub async fn get_info(&self) -> Result<DaemonInfo, String> {
        let url = format!("{}/getinfo", self.node.url());
        let resp = self.client.get(&url).send().await.map_err(why_no_answer)?;
        self.read_json(resp).await
    }

    /// Owner addresses of every registered alias.
    pub async fn get_alias_owner_addresses(&self) -> Result<Vec<String>, String> {
        let url = format!("{}/get_all_aliases", self.node.url());
        let resp = self.client.get(&url).send().await
            .map_err(|e| format!("HTTP: {}", e))?;
        let val: serde_json::Value = resp.json().await
            .map_err(|e| format!("JSON: {}", e))?;
        let aliases = val.get("aliases").and_then(|a| a.as_array())
            .ok_or("missing aliases")?;
        Ok(aliases.iter()
            .filter_map(|a| a.get("address").and_then(|x| x.as_str()).map(String::from))
            .collect())
    }

    pub async fn get_height(&self) -> Result<u64, String> {
        let resp = self.json_rpc::<serde_json::Value>("getblockcount", serde_json::json!({})).await?;
        resp.get("count").and_then(|v| v.as_u64())
            .ok_or("missing count".into())
    }

    pub async fn get_block_hash(&self, height: u64) -> Result<String, String> {
        self.json_rpc::<String>("on_getblockhash", serde_json::json!([height])).await
    }

    pub async fn send_raw_tx(&self, tx_hex: &str) -> Result<String, String> {
        let url = format!("{}/sendrawtransaction", self.node.url());
        let resp = self.client.post(&url)
            .json(&serde_json::json!({"tx_as_hex": tx_hex}))
            .send().await.map_err(|e| format!("HTTP: {}", e))?;
        let val: serde_json::Value = resp.json().await
            .map_err(|e| format!("JSON: {}", e))?;
        val["status"].as_str().map(|s| s.to_string())
            .ok_or("missing status".into())
    }

    /// Binary POST helper for the .bin endpoints.
    async fn post_bin(&self, path: &str, body: Vec<u8>) -> Result<Vec<u8>, String> {
        let url = format!("{}{}", self.node.url(), path);
        let resp = self.client.post(&url)
            .header("Content-Type", "application/octet-stream")
            .body(body)
            .send().await
            .map_err(|e| format!("HTTP: {}", e))?;
        if !resp.status().is_success() {
            return Err(format!("HTTP {} from {}", resp.status(), path));
        }
        resp.bytes().await.map(|b| b.to_vec()).map_err(|e| format!("body: {}", e))
    }

    /// /queryblockslite.bin — incremental block + tx-prefix sync.
    pub async fn query_blocks_lite(
        &self,
        block_ids: &[[u8; 32]],
        timestamp: u64,
    ) -> Result<fuego_sdk::serialization::QueryBlocksLiteResponse, String> {
        use fuego_sdk::serialization::{parse_query_blocks_lite_response, query_blocks_lite_request};
        let body = query_blocks_lite_request(block_ids, timestamp);
        let resp = self.post_bin("/queryblockslite.bin", body).await?;
        parse_query_blocks_lite_response(&resp).map_err(|e| e.to_string())
    }

    /// /getrandom_outs.bin — decoy outputs for the given amounts.
    pub async fn get_random_outs(
        &self,
        amounts: &[u64],
        outs_count: u64,
    ) -> Result<Vec<fuego_sdk::serialization::RandomOutsForAmount>, String> {
        use fuego_sdk::serialization::{get_random_outs_request, parse_get_random_outs_response};
        let body = get_random_outs_request(amounts, outs_count);
        let resp = self.post_bin("/getrandom_outs.bin", body).await?;
        parse_get_random_outs_response(&resp).map_err(|e| e.to_string())
    }

    /// /get_o_indexes.bin — global output indices of a transaction, aligned
    /// with its outputs. Request: KV doc {txid: 32-byte hash}. Response:
    /// KV doc {o_indexes: array<uint64>, status: string}.
    pub async fn get_o_indexes(&self, tx_hash: &[u8; 32]) -> Result<Vec<u64>, String> {
        use fuego_sdk::serialization::{
            get_o_indexes_request, parse_get_o_indexes_response,
        };
        let body = get_o_indexes_request(tx_hash);
        let resp = self.post_bin("/get_o_indexes.bin", body).await?;
        parse_get_o_indexes_response(&resp).map_err(|e| e.to_string())
    }

    /// /getrandom_commitment_outs.bin — decoy commitment outputs for a
    /// single amount.
    pub async fn get_random_commitment_outs(
        &self,
        amount: u64,
        outs_count: u64,
        max_height: u32,
        ring_term: u32,
    ) -> Result<Vec<fuego_sdk::serialization::RandomCommitmentOutEntry>, String> {
        use fuego_sdk::serialization::{
            get_random_commitment_outs_request, parse_get_random_commitment_outs_response,
        };
        let body = get_random_commitment_outs_request(amount, outs_count, max_height, ring_term);
        let resp = self.post_bin("/getrandom_commitment_outs.bin", body).await?;
        parse_get_random_commitment_outs_response(&resp).map_err(|e| e.to_string())
    }

    /// REST call. fuegod has no json_rpc method for these paths.
    async fn post_rest(&self, path: &str, body: serde_json::Value) -> Result<serde_json::Value, String> {
        let url = format!("{}{}", self.node.url(), path);
        let resp = self.client.post(&url).json(&body).send().await
            .map_err(|e| format!("HTTP: {}", e))?;
        if !resp.status().is_success() {
            return Err(format!("HTTP {} from {}", resp.status(), path));
        }
        let val: serde_json::Value = self.read_json(resp).await?;
        match val.get("status").and_then(|s| s.as_str()) {
            Some("OK") => Ok(val),
            other => Err(format!("{} status: {}", path, other.unwrap_or("missing"))),
        }
    }

    /// /amm_pool_info — Hearth pool reserves and spot price.
    pub async fn amm_pool_info(&self) -> Result<(u64, u64, u64), String> {
        let (reserve_xfg, reserve_heat, _shares, spot_price) = self.amm_pool_full().await?;
        Ok((reserve_xfg, reserve_heat, spot_price))
    }

    /// /amm_pool_info — full Hearth pool state including LP share supply.
    pub async fn amm_pool_full(&self) -> Result<(u64, u64, u64, u64), String> {
        let val = self.post_rest("/amm_pool_info", serde_json::json!({})).await?;
        Ok((
            required_u64(&val, "reserve_xfg")?,
            required_u64(&val, "reserve_heat")?,
            required_u64(&val, "total_lp_shares")?,
            required_u64(&val, "spot_price")?,
        ))
    }

    /// /amm_quote: `direction` 0 sells XFG, 1 sells HEAT.
    pub async fn amm_quote(&self, input_amount: u64, direction: u8) -> Result<AmmQuote, String> {
        let val = self
            .post_rest(
                "/amm_quote",
                serde_json::json!({ "input_amount": input_amount, "direction": direction }),
            )
            .await?;
        Ok(AmmQuote {
            expected_output: required_u64(&val, "expected_output")?,
            price_impact_bps: required_u64(&val, "price_impact_bps")?,
            fee: required_u64(&val, "fee")?,
            mint_output: required_u64(&val, "mint_output")?,
        })
    }

    /// /getheight: the height the next block will have.
    pub async fn next_block_height(&self) -> Result<u64, String> {
        let val = self.post_rest("/getheight", serde_json::json!({})).await?;
        required_u64(&val, "height")
    }

    /// /get_limit_orders: every order the chain still holds.
    pub async fn get_limit_orders(&self) -> Result<Vec<LimitOrder>, String> {
        let val = self
            .post_rest(
                "/get_limit_orders",
                serde_json::json!({ "active_only": false, "limit": 0, "offset": 0 }),
            )
            .await?;
        val.get("orders")
            .and_then(|o| o.as_array())
            .ok_or("daemon reply has no orders")?
            .iter()
            .map(LimitOrder::from_reply)
            .collect()
    }

    /// /estimate_cd_yield — interest a CD would pay today.
    pub async fn estimate_cd_yield(
        &self,
        amount: u64,
        creation_height: u32,
        term: u32,
    ) -> Result<CdYield, String> {
        let val = self
            .post_rest(
                "/estimate_cd_yield",
                serde_json::json!({
                    "amount": amount,
                    "creation_height": creation_height,
                    "term": term,
                }),
            )
            .await?;
        Ok(CdYield {
            estimated_interest: required_u64(&val, "estimated_interest")?,
            claimable_interest: required_u64(&val, "claimable_interest")?,
        })
    }

    /// /is_key_image_spent (JSON-RPC). Returns an error if the daemon does
    /// not provide the endpoint (older builds); callers fall back to
    /// scan-based spent tracking.
    pub async fn is_key_image_spent(&self, key_image: &[u8; 32]) -> Result<bool, String> {
        let val = self
            .json_rpc::<serde_json::Value>(
                "is_key_image_spent",
                serde_json::json!({ "key_image": hex::encode(key_image) }),
            )
            .await?;
        val.get("spent")
            .and_then(|v| v.as_bool())
            .ok_or_else(|| format!("bad is_key_image_spent response: {}", val))
    }

    async fn json_rpc<T: serde::de::DeserializeOwned>(
        &self, method: &str, params: serde_json::Value,
    ) -> Result<T, String> {
        let url = format!("{}/json_rpc", self.node.url());
        let req = JsonRpcRequest {
            jsonrpc: "2.0".into(),
            id: "1".into(),
            method: method.into(),
            params,
        };
        let resp: JsonRpcResponse<T> = self.client.post(&url)
            .json(&req).send().await
            .map_err(|e| format!("HTTP: {}", e))?
            .json().await
            .map_err(|e| format!("JSON: {}", e))?;
        if let Some(err) = resp.error {
            Err(format!("RPC: {}", err.message))
        } else {
            resp.result.ok_or("no result".into())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mock_fuegod::MockFuegod;
    use serde_json::json;

    fn hearth_replies(target: &str, _body: &serde_json::Value) -> Option<serde_json::Value> {
        match target {
            "/amm_pool_info" => Some(json!({
                "status": "OK", "reserve_xfg": 800, "reserve_heat": 100,
                "total_lp_shares": 282, "spot_price": 1_250_000
            })),
            "/amm_quote" => Some(json!({
                "status": "OK", "expected_output": 9, "price_impact_bps": 2,
                "fee": 1, "mint_output": 11
            })),
            "/estimate_cd_yield" => Some(json!({
                "status": "OK", "estimated_interest": 7, "claimable_interest": 5
            })),
            _ => None,
        }
    }

    #[tokio::test]
    async fn hearth_calls_post_json_to_rest_paths() {
        let fuegod = MockFuegod::start(hearth_replies).await;
        let daemon = DaemonClient::new(&fuegod.url);

        assert_eq!(daemon.amm_pool_info().await.unwrap(), (800, 100, 1_250_000));
        assert_eq!(daemon.amm_pool_full().await.unwrap(), (800, 100, 282, 1_250_000));
        assert_eq!(daemon.amm_quote(1000, 1).await.unwrap().expected_output, 9);
        assert_eq!(daemon.estimate_cd_yield(5, 6, 7).await.unwrap().claimable_interest, 5);

        let seen: Vec<(String, String)> = fuegod
            .requests()
            .into_iter()
            .map(|r| (r.method, r.target))
            .collect();
        let post = |path: &str| ("POST".to_string(), path.to_string());
        assert_eq!(
            seen,
            vec![
                post("/amm_pool_info"),
                post("/amm_pool_info"),
                post("/amm_quote"),
                post("/estimate_cd_yield"),
            ]
        );
        assert_eq!(fuegod.requests()[2].body, json!({"input_amount": 1000, "direction": 1}));
        assert_eq!(
            fuegod.requests()[3].body,
            json!({"amount": 5, "creation_height": 6, "term": 7})
        );
    }

    #[tokio::test]
    async fn a_missing_field_is_an_error_never_zero() {
        let fuegod = MockFuegod::start(|_, _| Some(json!({"status": "OK"}))).await;
        let daemon = DaemonClient::new(&fuegod.url);

        assert_eq!(daemon.amm_pool_info().await.unwrap_err(), "daemon reply has no reserve_xfg");
        assert!(daemon.amm_pool_full().await.is_err());
        assert!(daemon.amm_quote(1, 0).await.is_err());
        assert!(daemon.estimate_cd_yield(1, 1, 1).await.is_err());
    }

    #[tokio::test]
    async fn a_refusing_daemon_is_an_error() {
        let fuegod = MockFuegod::start(|_, _| Some(json!({
            "status": "Failed", "reserve_xfg": 1, "reserve_heat": 1,
            "total_lp_shares": 1, "spot_price": 1
        })))
        .await;
        assert!(DaemonClient::new(&fuegod.url).amm_pool_full().await.is_err());
    }
}
