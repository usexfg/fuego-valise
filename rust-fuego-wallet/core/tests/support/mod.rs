#![allow(dead_code)]

use serde_json::Value;
use std::io::{Read, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

/// The stand-in node, compiled once. A real binary, so that its process is
/// recognised the way fuegod's would be.
pub fn fake_fuegod() -> &'static Path {
    static BINARY: OnceLock<PathBuf> = OnceLock::new();
    BINARY.get_or_init(|| {
        let dir = Path::new(env!("CARGO_TARGET_TMPDIR")).join(env!("CARGO_CRATE_NAME"));
        std::fs::create_dir_all(&dir).unwrap();
        let binary = dir.join("fuegod");
        let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/support/fake_fuegod.rs");
        let rustc = std::env::var("RUSTC").unwrap_or_else(|_| "rustc".into());
        let status = Command::new(rustc)
            .args(["--edition", "2021", "-o"])
            .arg(&binary)
            .arg(source)
            .status()
            .unwrap();
        assert!(status.success(), "stand-in node did not compile");
        std::fs::canonicalize(binary).unwrap()
    })
}

/// A node data directory, and the stand-ins that were started in it.
pub struct NodeDir(pub PathBuf);

impl NodeDir {
    pub fn new(data_dir: &Path, conf: &str) -> Self {
        let dir = data_dir.join("fuegod");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("fake.conf"), conf).unwrap();
        Self(dir)
    }

    pub fn pids(&self, event: &str) -> Vec<u32> {
        std::fs::read_to_string(self.0.join("events.log"))
            .unwrap_or_default()
            .lines()
            .filter_map(|l| l.strip_prefix(event)?.strip_prefix(' ')?.parse().ok())
            .collect()
    }

    pub fn alive(&self) -> Vec<u32> {
        let mut pids = self.pids("start");
        pids.retain(|pid| is_stand_in(*pid));
        pids
    }
}

impl Drop for NodeDir {
    fn drop(&mut self) {
        for pid in self.alive() {
            signal(pid, "-KILL");
        }
    }
}

/// False for zombies, whose `exe` link cannot be read.
fn is_stand_in(pid: u32) -> bool {
    std::fs::read_link(format!("/proc/{}/exe", pid)).is_ok_and(|exe| exe == fake_fuegod())
}

pub fn signal(pid: u32, name: &str) {
    let _ = Command::new("kill").args([name, &pid.to_string()]).status();
}

pub fn request(port: u16, method: &str, path: &str, token: Option<&str>, body: &str) -> Option<String> {
    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    let mut stream = TcpStream::connect_timeout(&address, Duration::from_secs(1)).ok()?;
    stream.set_read_timeout(Some(Duration::from_secs(5))).ok()?;
    let auth = token.map_or(String::new(), |t| format!("Authorization: Bearer {}\r\n", t));
    write!(
        stream,
        "{} {} HTTP/1.1\r\nHost: 127.0.0.1\r\n{}Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        method, path, auth, body.len(), body
    )
    .ok()?;
    let mut reply = String::new();
    stream.read_to_string(&mut reply).ok()?;
    Some(reply.split_once("\r\n\r\n")?.1.to_string())
}

pub fn health(port: u16, token: Option<&str>) -> Option<Value> {
    serde_json::from_str(&request(port, "GET", "/health", token, "")?).ok()
}

pub fn wait_for<T>(what: &str, seconds: u64, mut probe: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(seconds);
    loop {
        if let Some(found) = probe() {
            return found;
        }
        assert!(Instant::now() < deadline, "timed out waiting for {}", what);
        std::thread::sleep(Duration::from_millis(50));
    }
}
