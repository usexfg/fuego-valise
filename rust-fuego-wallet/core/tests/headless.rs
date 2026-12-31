#![cfg(target_os = "linux")]

mod support;

use serde_json::Value;
use std::net::TcpListener;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};
use support::*;

const TOKEN: &str = "test-token-headless";

/// One isolated HOME and its ports; `slot` keeps tests apart.
struct Rig {
    // Declared first: it reads its pids from `home` when dropped.
    node: NodeDir,
    home: tempfile::TempDir,
    http: u16,
    rpc: u16,
    p2p: u16,
}

impl Rig {
    fn new(slot: u16, conf: &str) -> Self {
        let home = tempfile::tempdir().unwrap();
        let node = NodeDir::new(&home.path().join("fuego-wallet"), conf);
        std::fs::write(home.path().join("token"), TOKEN).unwrap();
        let base = 39000 + slot * 50;
        Self { node, home, http: base, rpc: base + 1, p2p: base + 30 }
    }

    fn command(&self, extra: &[&str]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_fuego_walletd"));
        command
            .env_clear()
            .env("HOME", self.home.path())
            .env("XDG_DATA_HOME", self.home.path())
            .env("PATH", self.home.path())
            .env("FUEGO_FUEGOD_BIN", fake_fuegod())
            .current_dir(self.home.path())
            .args(["-P", &self.http.to_string(), "serve", "--local", "--await-wallet"])
            .args(["--daemon-port", &self.rpc.to_string()])
            .args(["--p2p-port", &self.p2p.to_string()])
            .arg("--auth-token-file")
            .arg(self.home.path().join("token"))
            .args(extra)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        command
    }

    fn start(&self, extra: &[&str]) -> Walletd {
        Walletd(self.command(extra).spawn().unwrap())
    }

    fn health(&self) -> Option<Value> {
        health(self.http, Some(TOKEN))
    }

    fn wait_phase(&self, phase: &str, seconds: u64) -> Value {
        wait_for(phase, seconds, || self.health().filter(|h| h["phase"] == phase))
    }
}

struct Walletd(Child);

impl Walletd {
    fn exits_within(&mut self, seconds: u64) {
        let status = wait_for("walletd to exit", seconds, || self.0.try_wait().unwrap());
        assert!(status.success(), "walletd exited with {}", status);
    }
}

impl Drop for Walletd {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn health_reports_loading_within_two_seconds_and_a_slow_node_is_left_alone() {
    let rig = Rig::new(0, "load=20");
    let launched = Instant::now();
    let _walletd = rig.start(&[]);
    let health = rig.wait_phase("loading", 2);
    assert!(launched.elapsed() < Duration::from_secs(2));
    assert_eq!(health["contract"], 1);
    assert_eq!(health["status"], "degraded");
    assert_eq!(health["node"]["mode"], "local");
    assert_eq!(health["node"]["rpc_port"], rig.rpc);
    assert_eq!(health["node"]["running"], true);
    let ready = rig.wait_phase("ready", 30);
    assert_eq!(ready["status"], "ok");
    assert_eq!(ready["node"]["height"], 5);
    assert_eq!(ready["node"]["restarts"], 0);
    assert_eq!(rig.node.pids("start").len(), 1);
}

#[test]
fn a_node_killed_five_times_returns_each_time() {
    let rig = Rig::new(1, "");
    let _walletd = rig.start(&[]);
    for round in 1..=5 {
        rig.wait_phase("ready", 40);
        let alive = rig.node.alive();
        assert_eq!(alive.len(), 1);
        signal(alive[0], "-KILL");
        let down = rig.wait_phase("degraded", 5);
        assert_eq!(down["node"]["running"], false);
        assert!(down["node"]["next_retry_secs"].as_u64().is_some());
        assert!(health(rig.http, None).unwrap()["node"]["last_error"].is_null());
        assert!(down["node"]["last_error"].as_str().unwrap().starts_with("fuegod stopped"));
        wait_for("the node to return", 40, || {
            (rig.node.pids("start").len() == round + 1).then_some(())
        });
    }
    let ready = rig.wait_phase("ready", 10);
    assert_eq!(ready["node"]["restarts"], 5);
}

#[test]
fn sigterm_stops_the_node_politely_and_reports_stopping() {
    let rig = Rig::new(2, "save=3");
    let mut walletd = rig.start(&[]);
    rig.wait_phase("ready", 10);
    let node = rig.node.alive()[0];
    signal(walletd.0.id(), "-TERM");
    rig.wait_phase("stopping", 2);
    walletd.exits_within(10);
    assert_eq!(rig.node.pids("term"), [node]);
    assert_eq!(rig.node.pids("saved"), [node]);
    assert!(rig.node.alive().is_empty());
}

#[test]
fn closing_stdin_stops_everything_only_with_exit_with_parent() {
    let rig = Rig::new(3, "");
    let mut walletd = rig.start(&[]);
    rig.wait_phase("ready", 10);
    drop(walletd.0.stdin.take());
    std::thread::sleep(Duration::from_secs(2));
    assert!(walletd.0.try_wait().unwrap().is_none());
    assert_eq!(rig.health().unwrap()["phase"], "ready");
    signal(walletd.0.id(), "-INT");
    walletd.exits_within(10);

    let mut command = rig.command(&["--exit-with-parent"]);
    command.stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut walletd = Walletd(command.spawn().unwrap());
    rig.wait_phase("ready", 10);
    // A dead parent takes the read ends of the log pipes with it.
    drop(walletd.0.stdout.take());
    drop(walletd.0.stderr.take());
    drop(walletd.0.stdin.take());
    walletd.exits_within(10);
    assert_eq!(rig.node.pids("saved").len(), 2);
    assert!(rig.node.alive().is_empty());
}

fn adopts_after_a_killed_walletd(slot: u16, lose_pid_file: bool) {
    let rig = Rig::new(slot, "");
    let walletd = rig.start(&[]);
    rig.wait_phase("ready", 10);
    let node = rig.node.alive()[0];
    drop(walletd);
    assert_eq!(rig.node.alive(), [node]);
    if lose_pid_file {
        std::fs::remove_file(rig.node.0.join("walletd-node.json")).unwrap();
    }

    let mut walletd = rig.start(&[]);
    let ready = rig.wait_phase("ready", 10);
    std::thread::sleep(Duration::from_secs(2));
    assert_eq!(ready["node"]["rpc_port"], rig.rpc);
    assert_eq!(rig.node.alive(), [node]);
    assert_eq!(rig.node.pids("start"), [node]);
    assert!(rig.node.pids("term").is_empty());
    signal(walletd.0.id(), "-TERM");
    walletd.exits_within(10);
    assert_eq!(rig.node.pids("saved"), [node]);
    assert!(rig.node.alive().is_empty());
}

#[test]
fn a_killed_walletd_adopts_its_node_from_the_pid_file() {
    adopts_after_a_killed_walletd(4, false);
}

#[test]
fn a_node_without_a_pid_file_is_found_by_its_command_line() {
    adopts_after_a_killed_walletd(5, true);
}

#[test]
fn an_adopted_node_that_dies_is_replaced() {
    let rig = Rig::new(10, "");
    let walletd = rig.start(&[]);
    rig.wait_phase("ready", 10);
    drop(walletd);
    let _walletd = rig.start(&[]);
    rig.wait_phase("ready", 10);
    let adopted = rig.node.alive()[0];
    signal(adopted, "-KILL");
    // At once, without the backoff wait, and not counted.
    wait_for("a new node", 2, || {
        rig.node.alive().first().filter(|pid| **pid != adopted).copied()
    });
    let ready = rig.wait_phase("ready", 10);
    assert_eq!(ready["node"]["restarts"], 0);
    assert_eq!(ready["node"]["consecutive_failures"], 0);
}

#[test]
fn a_loading_node_survives_the_loss_of_walletd_and_its_output_pipes() {
    let rig = Rig::new(11, "load=4");
    let output = rig.node.0.join("walletd-fuegod-output.log");
    std::fs::write(&output, "from an earlier run\n").unwrap();
    let mut command = rig.command(&[]);
    command.stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut walletd = Walletd(command.spawn().unwrap());
    rig.wait_phase("loading", 5);
    let node = wait_for("the node", 5, || rig.node.alive().first().copied());
    drop(walletd.0.stdout.take());
    drop(walletd.0.stderr.take());
    drop(walletd);
    std::thread::sleep(Duration::from_secs(1));
    assert_eq!(rig.node.alive(), [node]);
    let written = std::fs::read_to_string(&output).unwrap();
    assert!(written.contains("working"));
    assert!(!written.contains("from an earlier run"));
}

#[test]
fn a_storage_error_in_the_output_file_quarantines_the_index_once() {
    let rig = Rig::new(12, "corrupt=1");
    std::fs::write(rig.node.0.join("blockindexes.dat"), "broken").unwrap();
    let _walletd = rig.start(&[]);
    let ready = rig.wait_phase("ready", 10);
    assert_eq!(ready["node"]["restarts"], 1);
    assert!(!rig.node.0.join("blockindexes.dat").exists());
}

#[test]
fn a_node_without_peers_is_syncing_not_ready() {
    let rig = Rig::new(13, "peers=0");
    let _walletd = rig.start(&[]);
    let alone = rig.wait_phase("syncing", 10);
    assert_eq!(alone["node"]["peers"], 0);
    std::fs::write(rig.node.0.join("fake.conf"), "peers=2").unwrap();
    assert_eq!(rig.wait_phase("ready", 10)["node"]["peers"], 2);
}

#[test]
fn two_left_over_nodes_block_a_third_until_one_is_gone() {
    let rig = Rig::new(14, "");
    let mut others: Vec<Child> = (0..2)
        .map(|i| {
            Command::new(fake_fuegod())
                .arg("--data-dir")
                .arg(&rig.node.0)
                .args(["--rpc-bind-port", &(rig.rpc + 5 + i).to_string()])
                .stdout(Stdio::null())
                .spawn()
                .unwrap()
        })
        .collect();
    wait_for("both", 5, || (rig.node.alive().len() == 2).then_some(()));
    let _walletd = rig.start(&[]);
    let blocked = rig.wait_phase("degraded", 5);
    assert_eq!(
        blocked["node"]["last_error"],
        "more than one fuegod may be using this node data"
    );
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(rig.node.pids("start").len(), 2);
    others[0].kill().unwrap();
    others[0].wait().unwrap();
    // The survivor is on a port this session did not choose: it is asked to
    // stop, and only then is a node started.
    wait_for("the replacement", 15, || {
        rig.health().filter(|h| h["phase"] == "ready")
    });
    assert_eq!(rig.node.pids("saved"), [others[1].id()]);
    assert_eq!(rig.node.pids("start").len(), 3);
    assert_eq!(rig.node.alive().len(), 1);
    others[1].wait().unwrap();
}

#[test]
fn a_left_over_node_of_another_network_is_stopped_and_replaced() {
    let rig = Rig::new(6, "");
    let walletd = rig.start(&[]);
    rig.wait_phase("ready", 10);
    let mainnet = rig.node.alive()[0];
    drop(walletd);
    let _walletd = rig.start(&["--testnet"]);
    wait_for("the replacement", 15, || {
        rig.node.alive().first().filter(|pid| **pid != mainnet).copied()
    });
    assert_eq!(rig.node.pids("saved"), [mainnet]);
    assert_eq!(rig.wait_phase("ready", 10)["node"]["rpc_port"], rig.rpc);
}

#[test]
fn a_pid_file_naming_another_program_is_never_signalled() {
    let rig = Rig::new(7, "");
    let mut bystander = Command::new("sleep").arg("60").spawn().unwrap();
    let record = serde_json::json!({
        "process": { "pid": bystander.id(), "exe": fake_fuegod(), "started": "1" },
        "rpc_port": rig.rpc, "testnet": false,
    });
    std::fs::write(rig.node.0.join("walletd-node.json"), record.to_string()).unwrap();
    let mut walletd = rig.start(&[]);
    rig.wait_phase("ready", 10);
    signal(walletd.0.id(), "-TERM");
    walletd.exits_within(10);
    assert!(bystander.try_wait().unwrap().is_none());
    bystander.kill().unwrap();
    bystander.wait().unwrap();
}

#[test]
fn ports_held_by_another_program_move_the_node_up() {
    let rig = Rig::new(8, "");
    let _rpc = TcpListener::bind(("127.0.0.1", rig.rpc)).unwrap();
    let _p2p = TcpListener::bind(("0.0.0.0", rig.p2p)).unwrap();
    let _walletd = rig.start(&[]);
    let ready = rig.wait_phase("ready", 15);
    assert_eq!(ready["node"]["rpc_port"], rig.rpc + 1);
    assert_eq!(
        std::fs::read_to_string(rig.node.0.join("p2p")).unwrap(),
        (rig.p2p + 1).to_string()
    );
}

#[test]
fn a_missing_fuegod_is_named_and_retried() {
    let rig = Rig::new(9, "");
    let mut command = rig.command(&[]);
    command.env_remove("FUEGO_FUEGOD_BIN");
    let _walletd = Walletd(command.spawn().unwrap());
    let health = rig.wait_phase("degraded", 5);
    assert_eq!(health["node"]["last_error"], "fuegod is missing from this install");
    assert_eq!(health["node"]["running"], false);
    let third = wait_for("three failed attempts", 15, || {
        rig.health()
            .filter(|h| h["phase"] == "degraded" && h["node"]["restarts"].as_u64() >= Some(3))
    });
    assert_eq!(third["node"]["restarts"], 3);
    assert_eq!(third["node"]["last_error"], "fuegod is missing from this install");
    assert!(!rig.home.path().join(".fuego-wallet").exists());
}
