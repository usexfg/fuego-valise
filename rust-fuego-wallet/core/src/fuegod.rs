//! The embedded fuegod: started, restarted when it dies, and stopped so that it
//! can write its block index. Killing it mid-write is what corrupts that index.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tokio::io::{AsyncBufReadExt, AsyncRead, BufReader};
use tokio::process::{Child, Command};
use tokio::sync::watch;

/// fuego-suite CryptoNoteConfig.h P2P_DEFAULT_PORT and P2P_DEFAULT_PORT_TESTNET.
const MAINNET_P2P_PORT: u16 = 10808;
const TESTNET_P2P_PORT: u16 = 20808;
/// Tried in turn: another fuegod on this computer may hold the usual port.
const P2P_PORTS_TRIED: u16 = 10;
const OUTPUT_LINES_KEPT: usize = 40;
const STOP_GRACE: Duration = Duration::from_secs(60);
const EXTERNAL_NODE_POLL: Duration = Duration::from_secs(5);
const FIRST_RESTART_DELAY: Duration = Duration::from_secs(2);
const LONGEST_RESTART_DELAY: Duration = Duration::from_secs(60);
/// A node that ran this long was healthy; its next crash starts the delays afresh.
const HEALTHY_RUN: Duration = Duration::from_secs(300);

#[derive(Clone, Debug)]
pub struct LocalNode {
    pub port: u16,
    pub testnet: bool,
    pub data_dir: PathBuf,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct LocalNodeState {
    /// Why the last run ended or never began; cleared by a healthy run.
    pub failure: Option<String>,
    pub restarts: u32,
}

type RecentOutput = Arc<Mutex<VecDeque<String>>>;

impl LocalNode {
    pub fn url(&self) -> String {
        format!("http://127.0.0.1:{}", self.port)
    }

    /// Keeps a fuegod running until `stop` turns true, then ends the one it started.
    /// A node somebody else runs on the port is used and left alone.
    pub async fn supervise(self, state: watch::Sender<LocalNodeState>, mut stop: watch::Receiver<bool>) {
        self.end_leftover_node().await;
        let mut delay = FIRST_RESTART_DELAY;
        while !*stop.borrow() {
            if self.port_is_taken().await {
                tokio::select! {
                    _ = stop.changed() => return,
                    _ = tokio::time::sleep(EXTERNAL_NODE_POLL) => continue,
                }
            }
            let started = Instant::now();
            let failure = match self.run_once(&mut stop).await {
                RunEnd::Stopped => return,
                RunEnd::Failed(failure) => failure,
            };
            log::error!("fuegod: {failure}");
            if started.elapsed() >= HEALTHY_RUN {
                delay = FIRST_RESTART_DELAY;
            }
            if is_storage_error(&failure) {
                quarantine_blockindexes(&self.data_dir, self.testnet);
            }
            state.send_modify(|s| {
                s.failure = Some(failure);
                s.restarts += 1;
            });
            tokio::select! {
                _ = stop.changed() => return,
                _ = tokio::time::sleep(delay) => {}
            }
            delay = (delay * 2).min(LONGEST_RESTART_DELAY);
        }
    }

    async fn run_once(&self, stop: &mut watch::Receiver<bool>) -> RunEnd {
        let output = RecentOutput::default();
        let mut child = match self.spawn(&output).await {
            Ok(child) => child,
            Err(e) => return RunEnd::Failed(e),
        };
        self.remember_pid(child.id());
        tokio::select! {
            exit = child.wait() => {
                self.remember_pid(None);
                let exit = exit.map_or_else(|e| e.to_string(), |status| status.to_string());
                RunEnd::Failed(format!("stopped ({exit}): {}", last_words(&output)))
            }
            _ = stop.changed() => {
                end_child(&mut child).await;
                self.remember_pid(None);
                RunEnd::Stopped
            }
        }
    }

    async fn spawn(&self, output: &RecentOutput) -> Result<Child, String> {
        let fuegod = match crate::release::find_fuegod() {
            Ok(fuegod) => fuegod,
            Err(_) => crate::release::ensure_binaries().await?.0,
        };
        std::fs::create_dir_all(&self.data_dir).map_err(|e| format!("cannot create its folder: {e}"))?;
        log::info!("starting {} on port {}", fuegod.display(), self.port);
        let mut command = Command::new(&fuegod);
        command
            .arg("--data-dir").arg(&self.data_dir)
            .args(["--rpc-bind-ip", "127.0.0.1", "--rpc-bind-port", &self.port.to_string()])
            .args(["--p2p-bind-port", &self.p2p_port().to_string()])
            .args(["--log-level", "1", "--no-console"])
            .args(self.testnet.then_some("--testnet"))
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        #[cfg(windows)]
        command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
        let mut child = command.spawn().map_err(|e| format!("cannot start {}: {e}", fuegod.display()))?;
        keep_recent_lines(child.stdout.take(), output.clone());
        keep_recent_lines(child.stderr.take(), output.clone());
        Ok(child)
    }

    /// Passed to fuegod because it takes mainnet's port even with --testnet.
    fn p2p_port(&self) -> u16 {
        let usual = if self.testnet { TESTNET_P2P_PORT } else { MAINNET_P2P_PORT };
        (usual..usual + P2P_PORTS_TRIED)
            .find(|port| std::net::TcpListener::bind(("0.0.0.0", *port)).is_ok())
            .unwrap_or(usual)
    }

    async fn port_is_taken(&self) -> bool {
        tokio::net::TcpStream::connect(("127.0.0.1", self.port)).await.is_ok()
    }

    fn pid_file(&self) -> PathBuf {
        self.data_dir.join("walletd-fuegod.pid")
    }

    fn remember_pid(&self, pid: Option<u32>) {
        let written = match pid {
            Some(pid) => std::fs::write(self.pid_file(), pid.to_string()),
            None => std::fs::remove_file(self.pid_file()),
        };
        if let Err(e) = written {
            log::warn!("{}: {e}", self.pid_file().display());
        }
    }

    /// Ends the fuegod of a walletd that was killed: it may be an older version,
    /// and it holds the block files.
    async fn end_leftover_node(&self) {
        #[cfg(unix)]
        {
            let Ok(recorded) = std::fs::read_to_string(self.pid_file()) else { return };
            if let Ok(pid) = recorded.trim().parse::<i32>() {
                if pid > 1 && runs_on_folder(pid, &self.data_dir).await {
                    log::warn!("ending fuegod {pid}, left behind by an earlier walletd");
                    end_process(pid, || async { runs_on_folder(pid, &self.data_dir).await }).await;
                }
            }
            self.remember_pid(None);
        }
    }
}

enum RunEnd {
    Stopped,
    Failed(String),
}

/// Whether `pid` still is a fuegod started on `folder`, not a process that got its number.
#[cfg(unix)]
async fn runs_on_folder(pid: i32, folder: &Path) -> bool {
    let Ok(listing) = Command::new("ps").args(["-ww", "-o", "args=", "-p", &pid.to_string()]).output().await
    else {
        return false;
    };
    let args = String::from_utf8_lossy(&listing.stdout);
    args.contains("fuegod") && args.contains(&format!("--data-dir {} ", folder.display()))
}

#[cfg(unix)]
async fn end_process<Alive: std::future::Future<Output = bool>>(pid: i32, is_alive: impl Fn() -> Alive) {
    let signal = |signal| unsafe { libc::kill(pid, signal) };
    signal(libc::SIGTERM);
    let deadline = Instant::now() + STOP_GRACE;
    while is_alive().await {
        if Instant::now() > deadline {
            signal(libc::SIGKILL);
            return;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

async fn end_child(child: &mut Child) {
    #[cfg(unix)]
    if let Some(pid) = child.id() {
        unsafe { libc::kill(pid as i32, libc::SIGTERM) };
        if tokio::time::timeout(STOP_GRACE, child.wait()).await.is_ok() {
            return;
        }
        log::error!("fuegod did not stop within {}s, killing it", STOP_GRACE.as_secs());
    }
    let _ = child.kill().await;
}

fn keep_recent_lines(pipe: Option<impl AsyncRead + Unpin + Send + 'static>, output: RecentOutput) {
    let Some(pipe) = pipe else { return };
    tokio::spawn(async move {
        let mut reader = BufReader::new(pipe);
        let mut line = Vec::new();
        while reader.read_until(b'\n', &mut line).await.is_ok_and(|read| read > 0) {
            let text = String::from_utf8_lossy(&line).trim_end().to_string();
            log::debug!("fuegod: {text}");
            let mut kept = output.lock().unwrap();
            if kept.len() == OUTPUT_LINES_KEPT {
                kept.pop_front();
            }
            kept.push_back(text);
            line.clear();
        }
    });
}

/// The last lines that name an error, else the last line.
fn last_words(output: &RecentOutput) -> String {
    let kept = output.lock().unwrap();
    let is_error = |line: &&String| {
        let line = line.to_lowercase();
        line.contains("error") || line.contains("exception") || line.contains("failed")
    };
    let errors: Vec<&str> = kept.iter().rev().filter(is_error).take(2).map(String::as_str).collect();
    match (errors.is_empty(), kept.back()) {
        (false, _) => errors.join(" / "),
        (true, Some(last)) => last.clone(),
        (true, None) => "no output".into(),
    }
}

/// How a damaged blockindexes.dat shows itself while the chain loads.
fn is_storage_error(failure: &str) -> bool {
    failure.contains("IInputStream")
}

/// Moves a damaged index aside; fuegod rebuilds it from blocks.dat.
fn quarantine_blockindexes(folder: &Path, testnet: bool) {
    let names: &[&str] =
        if testnet { &["testnet_testnet_blockindexes.dat", "blockindexes.dat"] } else { &["blockindexes.dat"] };
    let Some(index) = names.iter().map(|name| folder.join(name)).find(|path| path.is_file()) else { return };
    let moment = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_secs());
    let aside = PathBuf::from(format!("{}.bak-corrupt-{moment}", index.display()));
    match std::fs::rename(&index, &aside) {
        Ok(()) => log::warn!("moved the damaged {} to {}", index.display(), aside.display()),
        Err(e) => log::warn!("cannot move {}: {e}", index.display()),
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    /// `release` reads the binary's path from the environment, which all tests share.
    static FUEGOD_BIN: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    fn stand_in(folder: &Path, body: &str) {
        let script = folder.join("fuegod");
        std::fs::write(&script, format!("#!/bin/bash\n{body}\n")).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::env::set_var("FUEGO_FUEGOD_BIN", &script);
    }

    fn free_port() -> u16 {
        std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
    }

    struct Supervised {
        state: watch::Receiver<LocalNodeState>,
        stop: watch::Sender<bool>,
        task: tokio::task::JoinHandle<()>,
    }

    fn supervise(port: u16, data_dir: &Path) -> Supervised {
        let (state_tx, state) = watch::channel(LocalNodeState::default());
        let (stop, stopped) = watch::channel(false);
        let node = LocalNode { port, testnet: false, data_dir: data_dir.to_path_buf() };
        Supervised { state, stop, task: tokio::spawn(node.supervise(state_tx, stopped)) }
    }

    async fn appears(path: &Path) {
        for _ in 0..100 {
            if path.exists() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        panic!("{} did not appear", path.display());
    }

    #[tokio::test]
    async fn a_node_that_dies_is_started_again_and_its_error_reported() {
        let _one = FUEGOD_BIN.lock().await;
        let dir = tempfile::tempdir().unwrap();
        stand_in(dir.path(), "echo starting; echo 'ERROR no room left'; exit 3");
        let mut node = supervise(free_port(), &dir.path().join("data"));
        tokio::time::timeout(Duration::from_secs(20), node.state.wait_for(|s| s.restarts >= 2))
            .await
            .expect("restarted")
            .unwrap();
        assert!(node.state.borrow().failure.as_ref().unwrap().contains("no room left"));
        node.stop.send(true).unwrap();
        node.task.await.unwrap();
    }

    #[tokio::test]
    async fn stopping_lets_the_node_finish_its_writes() {
        let _one = FUEGOD_BIN.lock().await;
        let dir = tempfile::tempdir().unwrap();
        let (up, saved) = (dir.path().join("up"), dir.path().join("saved"));
        stand_in(
            dir.path(),
            &format!(
                "trap 'sleep 1; touch {}; exit 0' TERM; touch {}; while :; do sleep 0.1; done",
                saved.display(),
                up.display()
            ),
        );
        let node = supervise(free_port(), &dir.path().join("data"));
        appears(&up).await;
        node.stop.send(true).unwrap();
        node.task.await.unwrap();
        assert!(saved.exists(), "the node was killed before it could save");
        assert!(!dir.path().join("data/walletd-fuegod.pid").exists());
    }

    #[tokio::test]
    async fn a_node_left_behind_is_ended_before_a_new_one_starts() {
        let _one = FUEGOD_BIN.lock().await;
        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().join("data");
        std::fs::create_dir_all(&data).unwrap();
        stand_in(dir.path(), "touch \"$2/up-$$\"; while :; do sleep 0.1; done");
        let mut leftover = std::process::Command::new(dir.path().join("fuegod"))
            .arg("--data-dir").arg(&data).arg("--no-console")
            .spawn()
            .unwrap();
        appears(&data.join(format!("up-{}", leftover.id()))).await;
        std::fs::write(data.join("walletd-fuegod.pid"), leftover.id().to_string()).unwrap();
        let reaped = tokio::task::spawn_blocking(move || leftover.wait().unwrap());

        let node = supervise(free_port(), &data);
        let ended = tokio::time::timeout(Duration::from_secs(10), reaped).await;
        node.stop.send(true).unwrap();
        node.task.await.unwrap();
        assert!(!ended.expect("the leftover was ended").unwrap().success());
    }

    #[tokio::test]
    async fn a_recorded_number_that_now_belongs_to_another_program_is_left_alone() {
        let _one = FUEGOD_BIN.lock().await;
        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().join("data");
        std::fs::create_dir_all(&data).unwrap();
        stand_in(dir.path(), "while :; do sleep 0.1; done");
        let mut other = std::process::Command::new("sleep").arg("30").spawn().unwrap();
        std::fs::write(data.join("walletd-fuegod.pid"), other.id().to_string()).unwrap();
        let node = supervise(free_port(), &data);
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert!(other.try_wait().unwrap().is_none(), "an unrelated program was ended");
        other.kill().unwrap();
        other.wait().unwrap();
        node.stop.send(true).unwrap();
        node.task.await.unwrap();
    }

    #[test]
    fn testnet_leaves_mainnets_p2p_port_alone_and_a_taken_port_is_passed_over() {
        let node = |testnet| LocalNode { port: 1, testnet, data_dir: PathBuf::new() };
        let port = node(true).p2p_port();
        assert!((TESTNET_P2P_PORT..TESTNET_P2P_PORT + P2P_PORTS_TRIED).contains(&port));
        let _theirs = std::net::TcpListener::bind(("0.0.0.0", port)).unwrap();
        assert_ne!(node(true).p2p_port(), port);
        assert!(node(false).p2p_port() < TESTNET_P2P_PORT);
    }

    #[tokio::test]
    async fn a_node_somebody_else_runs_on_the_port_is_used_not_replaced() {
        let _one = FUEGOD_BIN.lock().await;
        let dir = tempfile::tempdir().unwrap();
        let up = dir.path().join("up");
        stand_in(dir.path(), &format!("touch {}", up.display()));
        let theirs = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let node = supervise(theirs.local_addr().unwrap().port(), &dir.path().join("data"));
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert!(!up.exists(), "a second fuegod was started");
        node.stop.send(true).unwrap();
        node.task.await.unwrap();
    }
}
