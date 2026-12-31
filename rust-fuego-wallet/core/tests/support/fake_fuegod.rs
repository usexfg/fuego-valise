use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_signal(_: i32) {
    STOP.store(true, Ordering::SeqCst);
}

extern "C" {
    fn signal(number: i32, handler: extern "C" fn(i32)) -> usize;
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let value = |flag: &str| {
        let at = args.iter().position(|a| a == flag)?;
        args.get(at + 1).cloned()
    };
    let data_dir = std::path::PathBuf::from(value("--data-dir").unwrap());
    let port: u16 = value("--rpc-bind-port").unwrap().parse().unwrap();
    let testnet = args.iter().any(|a| a == "--testnet");
    let conf = std::fs::read_to_string(data_dir.join("fake.conf")).unwrap_or_default();
    let setting = |name: &str| {
        conf.lines()
            .find_map(|l| l.strip_prefix(name)?.strip_prefix('='))
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(0)
    };
    let log = |event: &str| {
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(data_dir.join("events.log"))
            .unwrap();
        let line = format!("{} {}\n", event, std::process::id());
        file.write_all(line.as_bytes()).unwrap();
    };

    unsafe {
        signal(15, on_signal);
        signal(2, on_signal);
    }
    if let Some(p2p) = value("--p2p-bind-port") {
        std::fs::write(data_dir.join("p2p"), p2p).unwrap();
    }
    log("start");

    let ready_at = Instant::now() + Duration::from_secs(setting("load"));
    let mut listener = None;
    let mut last_output = Instant::now();
    loop {
        if STOP.swap(false, Ordering::SeqCst) {
            log("term");
            let _ = writeln!(std::io::stdout(), "saving");
            if setting("ignore_term") == 0 {
                std::thread::sleep(Duration::from_secs(setting("save")));
                log("saved");
                return;
            }
        }
        if listener.is_none() && Instant::now() >= ready_at {
            let bound = TcpListener::bind(("127.0.0.1", port)).unwrap();
            bound.set_nonblocking(true).unwrap();
            listener = Some(bound);
        }
        if last_output.elapsed() > Duration::from_millis(200) {
            let _ = writeln!(std::io::stdout(), "working ░▒▓");
            last_output = Instant::now();
        }
        if let Some(Ok((mut stream, _))) = listener.as_ref().map(TcpListener::accept) {
            let _ = stream.set_nonblocking(false);
            let _ = stream.set_read_timeout(Some(Duration::from_secs(1)));
            let _ = stream.read(&mut [0; 4096]);
            let body = format!(
                r#"{{"status":"OK","height":5,"last_known_block_index":4,"network":"{}"}}"#,
                if testnet { "testnet" } else { "mainnet" }
            );
            let _ = write!(
                stream,
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}
