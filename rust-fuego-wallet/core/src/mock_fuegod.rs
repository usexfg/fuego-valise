use std::sync::{Arc, Mutex};

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

#[derive(Clone, Debug)]
pub struct Recorded {
    pub method: String,
    pub target: String,
    pub body: serde_json::Value,
    pub raw: Vec<u8>,
}

/// Matches the whole request target, query included, as fuegod does.
pub struct MockFuegod {
    pub url: String,
    requests: Arc<Mutex<Vec<Recorded>>>,
}

type Responder = dyn Fn(&str, &serde_json::Value) -> Option<serde_json::Value> + Send + Sync;

impl MockFuegod {
    pub async fn start(
        responder: impl Fn(&str, &serde_json::Value) -> Option<serde_json::Value> + Send + Sync + 'static,
    ) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let requests = Arc::new(Mutex::new(Vec::new()));
        let responder: Arc<Responder> = Arc::new(responder);
        let seen = requests.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(serve(stream, responder.clone(), seen.clone()));
            }
        });
        Self { url, requests }
    }

    pub fn requests(&self) -> Vec<Recorded> {
        self.requests.lock().unwrap().clone()
    }
}

async fn serve(mut stream: TcpStream, responder: Arc<Responder>, seen: Arc<Mutex<Vec<Recorded>>>) {
    let Some(request) = read_request(&mut stream).await else { return };
    let reply = responder(&request.target, &request.body);
    seen.lock().unwrap().push(request);
    let (status, body) = match reply {
        Some(value) => match value.get("kv_hex").and_then(|v| v.as_str()) {
            Some(binary) => ("200 OK", hex::decode(binary).unwrap()),
            None => ("200 OK", value.to_string().into_bytes()),
        },
        None => ("404 Not Found", Vec::new()),
    };
    let response = format!(
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let mut response = response.into_bytes();
    response.extend_from_slice(&body);
    let _ = stream.write_all(&response).await;
}

async fn read_request(stream: &mut TcpStream) -> Option<Recorded> {
    let mut raw = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            return None;
        }
        raw.extend_from_slice(&chunk[..read]);
        let Some(split) = raw.windows(4).position(|w| w == b"\r\n\r\n") else { continue };
        let head = String::from_utf8_lossy(&raw[..split]).to_string();
        let length = head
            .lines()
            .filter_map(|line| line.split_once(':'))
            .find(|(name, _)| name.eq_ignore_ascii_case("content-length"))
            .and_then(|(_, value)| value.trim().parse::<usize>().ok())
            .unwrap_or(0);
        if raw.len() < split + 4 + length {
            continue;
        }
        let mut request_line = head.lines().next()?.split(' ');
        return Some(Recorded {
            method: request_line.next()?.to_string(),
            target: request_line.next()?.to_string(),
            body: serde_json::from_slice(&raw[split + 4..])
                .unwrap_or_else(|_| hex::encode(&raw[split + 4..]).into()),
            raw: raw[split + 4..].to_vec(),
        });
    }
}
