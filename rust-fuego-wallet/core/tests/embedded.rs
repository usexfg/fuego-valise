#![cfg(target_os = "linux")]

mod support;

use rust_fuego_wallet::embedded;
use serde_json::{json, Value};
use std::net::TcpStream;
use std::path::Path;
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant};
use support::*;

/// Keeps every record at every level, to prove what never reaches a log.
struct Capture(Mutex<String>);

static CAPTURE: Capture = Capture(Mutex::new(String::new()));

impl log::Log for Capture {
    fn enabled(&self, _: &log::Metadata) -> bool {
        true
    }
    fn log(&self, record: &log::Record) {
        let mut all = self.0.lock().unwrap();
        all.push_str(&format!("{}\n", record.args()));
    }
    fn flush(&self) {}
}

/// The service is one per process, so these tests take turns.
fn exclusive() -> MutexGuard<'static, ()> {
    static TURN: Mutex<()> = Mutex::new(());
    let turn = TURN.lock().unwrap_or_else(|e| e.into_inner());
    if log::set_logger(&CAPTURE).is_ok() {
        log::set_max_level(log::LevelFilter::Trace);
    }
    turn
}

fn start(config: Value) -> (u16, String) {
    let reply = embedded::start(&config.to_string());
    assert_eq!(reply["ok"], true, "{}", reply);
    (
        reply["port"].as_u64().unwrap() as u16,
        reply["token"].as_str().unwrap().to_string(),
    )
}

fn stop(wait: Duration) -> Value {
    embedded::stop(wait)
}

fn remote(data_dir: &Path) -> Value {
    json!({ "data_dir": data_dir, "mode": "remote", "remote_host": "127.0.0.1", "remote_port": 1 })
}

fn local(data_dir: &Path, port: u16) -> Value {
    json!({
        "data_dir": data_dir, "mode": "local", "fuegod_path": fake_fuegod(),
        "rpc_port": port, "p2p_port": port + 30,
    })
}

fn open_wallet(port: u16, token: &str) -> Value {
    let body = json!({
        "jsonrpc": "2.0", "id": 1, "method": "open_wallet",
        "params": { "seed": "07".repeat(32) },
    });
    let reply = request(port, "POST", "/json_rpc", Some(token), &body.to_string()).unwrap();
    serde_json::from_str(&reply).unwrap()
}

fn count(dir: &str) -> usize {
    std::fs::read_dir(dir).unwrap().count()
}

#[test]
fn fifty_starts_and_stops_leave_no_thread_socket_or_lock() {
    let _turn = exclusive();
    let dir = tempfile::tempdir().unwrap();
    let mut tokens = std::collections::HashSet::new();
    let mut baseline = (0, 0);
    let mut wallet_id = None;
    for round in 0..50 {
        let (port, token) = start(remote(dir.path()));
        assert!(tokens.insert(token.clone()), "a token was reused");
        let opened = open_wallet(port, &token);
        // A lock still held by the last round would fail here.
        let id = opened["result"]["id"].as_str().unwrap_or_else(|| panic!("{}", opened));
        assert_eq!(wallet_id.get_or_insert_with(|| id.to_string()), id);
        assert_eq!(embedded::status()["listening"], true);
        assert_eq!(stop(Duration::from_secs(2))["node_stopped"], true);
        assert!(TcpStream::connect(("127.0.0.1", port)).is_err());
        assert_eq!(embedded::status()["listening"], false);
        if round == 4 {
            std::thread::sleep(Duration::from_millis(500));
            baseline = (count("/proc/self/task"), count("/proc/self/fd"));
        }
    }
    std::thread::sleep(Duration::from_millis(500));
    let now = (count("/proc/self/task"), count("/proc/self/fd"));
    assert!(now.0 <= baseline.0 + 3, "threads {} -> {}", baseline.0, now.0);
    assert!(now.1 <= baseline.1 + 3, "descriptors {} -> {}", baseline.1, now.1);
}

#[test]
fn stop_returns_on_time_and_the_next_start_adopts_a_node_that_is_still_saving() {
    let _turn = exclusive();
    let dir = tempfile::tempdir().unwrap();
    let node = NodeDir::new(dir.path(), "ignore_term=1");
    let ready = || {
        let status = embedded::status();
        (status["phase"] == "ready").then_some(status)
    };
    start(local(dir.path(), 39700));
    wait_for("ready", 10, ready);
    let pid = node.alive()[0];

    let asked = Instant::now();
    let reply = stop(Duration::from_secs(2));
    assert!(asked.elapsed() < Duration::from_secs(4), "{:?}", asked.elapsed());
    assert_eq!(reply["ok"], true);
    assert_eq!(reply["node_stopped"], false);
    assert_eq!(node.pids("term"), [pid]);
    assert_eq!(node.alive(), [pid], "stop forced the node");

    start(local(dir.path(), 39700));
    assert_eq!(wait_for("ready", 10, ready)["node"]["rpc_port"], 39700);
    assert_eq!(node.pids("start"), [pid]);
    signal(pid, "-KILL");
    wait_for("a new node", 10, || {
        node.alive().first().filter(|p| **p != pid).copied()
    });
    std::fs::write(node.0.join("fake.conf"), "").unwrap();
    stop(Duration::from_secs(1));
}

#[test]
fn a_node_that_stops_politely_is_waited_for() {
    let _turn = exclusive();
    let dir = tempfile::tempdir().unwrap();
    let node = NodeDir::new(dir.path(), "save=1");
    start(local(dir.path(), 39750));
    wait_for("ready", 10, || (embedded::status()["phase"] == "ready").then_some(()));
    assert_eq!(embedded::start(&remote(dir.path()).to_string())["ok"], false);
    assert_eq!(stop(Duration::from_secs(10))["node_stopped"], true);
    assert_eq!(node.pids("saved").len(), 1);
    assert!(node.alive().is_empty());
    assert!(!node.0.join("walletd-node.json").exists());
}

#[test]
fn relisten_keeps_the_token_and_the_port() {
    let _turn = exclusive();
    let dir = tempfile::tempdir().unwrap();
    assert_eq!(embedded::relisten()["ok"], false);
    let (port, token) = start(remote(dir.path()));
    let again = embedded::relisten();
    assert_eq!(again["port"], port);
    assert_eq!(again["token"], token.as_str());
    assert!(health(port, Some(&token)).is_some());
    stop(Duration::from_secs(1));
}

#[test]
fn the_token_never_reaches_a_log_and_bad_config_is_not_quoted() {
    let _turn = exclusive();
    let dir = tempfile::tempdir().unwrap();
    let node = NodeDir::new(dir.path(), "");
    let (port, token) = start(local(dir.path(), 39800));
    wait_for("ready", 10, || (embedded::status()["phase"] == "ready").then_some(()));
    assert!(health(port, Some(&token)).is_some());
    open_wallet(port, &token);
    open_wallet(port, "wrong");
    let status = embedded::status().to_string();
    assert!(!status.contains(&token));
    stop(Duration::from_secs(5));
    let logs = CAPTURE.0.lock().unwrap().clone();
    let output = std::fs::read_to_string(node.0.join("walletd-fuegod-output.log")).unwrap();
    assert!(output.contains("working"), "the node output was not kept");
    assert!(!logs.contains("working"), "node output reached the app log");
    assert!(!output.contains(&token));
    assert!(!logs.contains(&token));
    assert!(!logs.contains(&"07".repeat(32)));
    for file in [node.0.join("events.log"), node.0.join("fake.conf")] {
        assert!(!std::fs::read_to_string(file).unwrap().contains(&token));
    }
    let refused = embedded::start(r#"{"mode":"secret-looking-value"}"#);
    assert_eq!(refused["error"], "invalid config");
}
