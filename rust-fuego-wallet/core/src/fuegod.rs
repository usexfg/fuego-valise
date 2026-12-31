use serde::{Deserialize, Serialize};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

/// Both output streams of the node, in its data directory. A file, unlike a pipe,
/// still takes writes after this process is gone.
pub const OUTPUT_FILE: &str = "walletd-fuegod-output.log";

const OUTPUT_TAIL_BYTES: u64 = 2048;

/// A process identified by more than its pid, so that a reused pid never matches.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ProcessIdentity {
    pub pid: u32,
    pub exe: PathBuf,
    pub started: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct NodeRecord {
    pub process: ProcessIdentity,
    pub rpc_port: u16,
    pub testnet: bool,
}

pub enum NodeProcess {
    Own(Child),
    Adopted(ProcessIdentity),
}

pub struct Node {
    pub process: NodeProcess,
    pub rpc_port: u16,
    pub testnet: bool,
}

impl Node {
    pub fn rpc_url(&self) -> String {
        rpc_url(self.rpc_port)
    }

    pub fn is_adopted(&self) -> bool {
        matches!(self.process, NodeProcess::Adopted(_))
    }

    pub fn pid(&self) -> u32 {
        match &self.process {
            NodeProcess::Own(child) => child.id(),
            NodeProcess::Adopted(identity) => identity.pid,
        }
    }

    /// `Some(reason)` once the process has ended.
    pub fn exit_reason(&mut self) -> Option<String> {
        match &mut self.process {
            NodeProcess::Own(child) => match child.try_wait() {
                Ok(Some(status)) => Some(status.to_string()),
                Ok(None) => None,
                Err(e) => Some(format!("wait failed: {}", e.kind())),
            },
            NodeProcess::Adopted(identity) => {
                (!is_running(identity)).then(|| "adopted process ended".to_string())
            }
        }
    }

    /// Asks the node to save and exit. Returns whether it ended within `wait`.
    pub async fn stop_politely(&mut self, wait: Duration) -> bool {
        if self.exit_reason().is_some() {
            return true;
        }
        let deadline = Instant::now() + wait;
        self.request_stop().await;
        loop {
            if self.exit_reason().is_some() {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    /// Collects the exit status of a child that outlives its supervisor.
    pub fn reap_in_background(self) {
        if let NodeProcess::Own(mut child) = self.process {
            std::thread::spawn(move || child.wait());
        }
    }

    /// Asks the node to save and exit; forces it only after `grace`.
    pub async fn stop(&mut self, grace: Duration) {
        if self.stop_politely(grace).await {
            return;
        }
        log::warn!(
            "fuegod did not stop within {}s; forcing it",
            grace.as_secs()
        );
        self.force_stop().await;
    }

    async fn request_stop(&mut self) {
        if let NodeProcess::Adopted(identity) = &self.process {
            if !is_running(identity) {
                return;
            }
        }
        os::request_stop(self.pid());
        #[cfg(windows)]
        {
            let url = format!("{}/stop_daemon", self.rpc_url());
            if let Ok(client) = reqwest::Client::builder()
                .timeout(Duration::from_secs(3))
                .build()
            {
                let _ = client.post(url).send().await;
            }
        }
    }

    async fn force_stop(&mut self) {
        match &mut self.process {
            NodeProcess::Own(child) => {
                let _ = child.kill();
            }
            NodeProcess::Adopted(identity) => {
                if is_running(identity) {
                    os::force_stop(identity.pid);
                }
            }
        }
        for _ in 0..100 {
            if self.exit_reason().is_some() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }
}

pub fn rpc_url(port: u16) -> String {
    format!("http://127.0.0.1:{}", port)
}

pub fn identify(pid: u32) -> Option<ProcessIdentity> {
    os::identify(pid)
}

fn is_running(identity: &ProcessIdentity) -> bool {
    identify(identity.pid).as_ref() == Some(identity)
}

/// Asks a child of this process to exit, and kills it after `grace`.
pub fn stop_child(child: &mut Child, grace: Duration) {
    if matches!(child.try_wait(), Ok(Some(_))) {
        return;
    }
    os::request_stop(child.id());
    let deadline = Instant::now() + grace;
    while Instant::now() < deadline {
        if matches!(child.try_wait(), Ok(Some(_))) {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let _ = child.kill();
    let _ = child.wait();
}

pub struct SpawnArgs<'a> {
    pub binary: &'a Path,
    pub data_dir: &'a Path,
    pub rpc_port: u16,
    pub p2p_port: Option<u16>,
    pub testnet: bool,
}

pub fn spawn(args: &SpawnArgs) -> std::io::Result<Node> {
    let mut cmd = Command::new(args.binary);
    cmd.arg("--data-dir")
        .arg(args.data_dir)
        .args(["--rpc-bind-port", &args.rpc_port.to_string()])
        .args(["--rpc-bind-ip", "127.0.0.1", "--log-level", "1"])
        // Headless under the GUI: no TTY on stdin, so the interactive
        // daemon console must stay off.
        .arg("--no-console");
    if let Some(port) = args.p2p_port {
        cmd.args(["--p2p-bind-port", &port.to_string()]);
    }
    if args.testnet {
        cmd.arg("--testnet");
    }
    let output = open_output(args.data_dir)?;
    cmd.stdin(Stdio::null())
        .stdout(output.try_clone()?)
        .stderr(output);
    detach_from_terminal_signals(&mut cmd);

    Ok(Node {
        process: NodeProcess::Own(cmd.spawn()?),
        rpc_port: args.rpc_port,
        testnet: args.testnet,
    })
}

/// Emptied for each start; appending keeps the two streams from overwriting.
fn open_output(data_dir: &Path) -> std::io::Result<std::fs::File> {
    let path = data_dir.join(OUTPUT_FILE);
    std::fs::create_dir_all(data_dir)?;
    std::fs::File::create(&path)?;
    std::fs::OpenOptions::new().append(true).open(path)
}

pub fn output_has_storage_error(data_dir: &Path) -> bool {
    output_tail(data_dir).is_some_and(|tail| tail.contains("IInputStream"))
}

fn output_tail(data_dir: &Path) -> Option<String> {
    let mut file = std::fs::File::open(data_dir.join(OUTPUT_FILE)).ok()?;
    let length = file.metadata().ok()?.len();
    file.seek(SeekFrom::Start(length.saturating_sub(OUTPUT_TAIL_BYTES)))
        .ok()?;
    let mut tail = Vec::new();
    file.take(OUTPUT_TAIL_BYTES).read_to_end(&mut tail).ok()?;
    Some(String::from_utf8_lossy(&tail).into_owned())
}

#[cfg(unix)]
pub fn detach_from_terminal_signals(cmd: &mut Command) {
    use std::os::unix::process::CommandExt;
    cmd.process_group(0);
}

#[cfg(windows)]
pub fn detach_from_terminal_signals(cmd: &mut Command) {
    use std::os::windows::process::CommandExt;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    cmd.creation_flags(CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP);
}

/// What the process list says about a node left over from an earlier walletd.
#[derive(Debug)]
pub enum Orphan {
    Absent,
    Found(NodeRecord),
    /// Starting a node now could put two on one data directory.
    Unsure(&'static str),
}

/// A running process that may be that node. `serves` holds its RPC port and
/// network, and is `None` when its data directory could not be confirmed.
struct Candidate {
    process: ProcessIdentity,
    serves: Option<(u16, bool)>,
}

/// Finds a left over node without a pid file. fuegod takes no lock on its data
/// directory, so this is what keeps a second node off it.
pub fn find_orphan(data_dir: &Path, binary: &Path) -> Orphan {
    let Ok(binary) = std::fs::canonicalize(binary) else {
        return Orphan::Absent;
    };
    let name = |path: &Path| path.file_name().map(|n| n.to_ascii_lowercase());
    let candidates = os::candidates(data_dir, &binary)
        .into_iter()
        .filter_map(|(pid, serves)| {
            let process = identify(pid)?;
            (name(&process.exe) == name(&binary)).then_some(Candidate { process, serves })
        })
        .collect();
    choose(candidates)
}

fn choose(mut candidates: Vec<Candidate>) -> Orphan {
    if candidates.len() > 1 {
        return Orphan::Unsure("more than one fuegod may be using this node data");
    }
    match candidates.pop() {
        None => Orphan::Absent,
        Some(Candidate {
            process,
            serves: Some((rpc_port, testnet)),
        }) => Orphan::Found(NodeRecord {
            process,
            rpc_port,
            testnet,
        }),
        Some(_) => Orphan::Unsure("a running fuegod could not be checked for this node data"),
    }
}

/// The data directory named by a node's arguments, its RPC port and network.
fn node_arguments(args: &[std::ffi::OsString]) -> Option<(PathBuf, u16, bool)> {
    let value_of = |flag: &str| {
        let at = args.iter().position(|a| a == flag)?;
        args.get(at + 1)
    };
    let data_dir = PathBuf::from(value_of("--data-dir")?);
    let port = value_of("--rpc-bind-port")?.to_str()?.parse().ok()?;
    Some((data_dir, port, args.iter().any(|a| a == "--testnet")))
}

/// Move a possibly-corrupt, rebuildable `blockindexes.dat` aside so the next
/// start rebuilds it from `blocks.dat`. Returns true when a quarantine
/// happened (caller should retry once).
pub fn quarantine_blockindexes(data_dir: &Path, testnet: bool) -> bool {
    // Mainnet + testnet index names used by the C++ daemon.
    let names: &[&str] = if testnet {
        &["testnet_testnet_blockindexes.dat", "blockindexes.dat"]
    } else {
        &["blockindexes.dat"]
    };
    for name in names {
        let src = data_dir.join(name);
        if src.is_file() {
            let backup = PathBuf::from(format!(
                "{}.bak-corrupt-{}",
                src.display(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_secs())
                    .unwrap_or(0),
            ));
            match std::fs::rename(&src, &backup) {
                Ok(()) => {
                    log::warn!(
                        "Quarantined corrupt {} -> {}",
                        src.display(),
                        backup.display()
                    );
                    return true;
                }
                Err(e) => log::warn!("Could not quarantine {}: {}", src.display(), e),
            }
        }
    }
    false
}

#[cfg(unix)]
mod os {
    use super::ProcessIdentity;
    use std::path::Path;

    extern "C" {
        fn kill(pid: i32, signal: i32) -> i32;
    }

    const SIGKILL: i32 = 9;
    const SIGTERM: i32 = 15;

    fn send(pid: u32, signal: i32) {
        // pid 0 and negative pids address whole process groups.
        if let Ok(pid @ 2..) = i32::try_from(pid) {
            unsafe {
                kill(pid, signal);
            }
        }
    }

    pub fn request_stop(pid: u32) {
        send(pid, SIGTERM);
    }

    pub fn force_stop(pid: u32) {
        send(pid, SIGKILL);
    }

    #[cfg(target_os = "linux")]
    pub fn identify(pid: u32) -> Option<ProcessIdentity> {
        let stat = std::fs::read_to_string(format!("/proc/{}/stat", pid)).ok()?;
        let fields: Vec<&str> = stat.rsplit_once(')')?.1.split_whitespace().collect();
        if matches!(fields.first(), Some(&"Z") | Some(&"X") | None) {
            return None;
        }
        let started = fields.get(19)?.to_string();
        let exe = std::fs::read_link(format!("/proc/{}/exe", pid)).ok()?;
        let exe = exe.to_string_lossy();
        let exe = exe.strip_suffix(" (deleted)").unwrap_or(&exe).into();
        Some(ProcessIdentity { pid, exe, started })
    }

    #[cfg(target_os = "linux")]
    pub fn candidates(data_dir: &Path, _binary: &Path) -> Vec<(u32, Option<(u16, bool)>)> {
        use std::os::unix::ffi::OsStringExt;
        let Ok(entries) = std::fs::read_dir("/proc") else {
            return Vec::new();
        };
        entries
            .filter_map(|entry| {
                let pid: u32 = entry.ok()?.file_name().to_str()?.parse().ok()?;
                let raw = std::fs::read(format!("/proc/{}/cmdline", pid)).ok()?;
                let args: Vec<_> = raw
                    .split(|b| *b == 0)
                    .map(|a| std::ffi::OsString::from_vec(a.to_vec()))
                    .collect();
                let (dir, port, testnet) = super::node_arguments(&args)?;
                (dir == data_dir).then_some((pid, Some((port, testnet))))
            })
            .collect()
    }

    #[cfg(not(target_os = "linux"))]
    fn ps(args: &[&str]) -> Option<String> {
        let out = std::process::Command::new("/bin/ps")
            .args(args)
            .env("LC_ALL", "C")
            .output()
            .ok()?;
        out.status
            .success()
            .then(|| String::from_utf8_lossy(&out.stdout).into_owned())
    }

    #[cfg(target_os = "macos")]
    fn executable_of(pid: u32) -> Option<std::path::PathBuf> {
        use std::os::unix::ffi::OsStringExt;
        extern "C" {
            fn proc_pidpath(pid: i32, buffer: *mut u8, size: u32) -> i32;
        }
        let mut buffer = vec![0u8; 4096];
        let len = unsafe {
            proc_pidpath(
                i32::try_from(pid).ok()?,
                buffer.as_mut_ptr(),
                buffer.len() as u32,
            )
        };
        if len <= 0 {
            return None;
        }
        buffer.truncate(len as usize);
        Some(std::ffi::OsString::from_vec(buffer).into())
    }

    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    fn executable_of(_pid: u32) -> Option<std::path::PathBuf> {
        None
    }

    #[cfg(not(target_os = "linux"))]
    pub fn identify(pid: u32) -> Option<ProcessIdentity> {
        let line = ps(&["-o", "stat=,lstart=", "-p", &pid.to_string()])?;
        let (state, started) = line.trim().split_once(char::is_whitespace)?;
        if state.starts_with('Z') {
            return None;
        }
        Some(ProcessIdentity {
            pid,
            exe: executable_of(pid)?,
            started: started.trim().to_string(),
        })
    }

    #[cfg(not(target_os = "linux"))]
    pub fn candidates(data_dir: &Path, _binary: &Path) -> Vec<(u32, Option<(u16, bool)>)> {
        let marker = format!(" --data-dir {} --rpc-bind-port ", data_dir.display());
        ps(&["-axww", "-o", "pid=,command="])
            .unwrap_or_default()
            .lines()
            .filter_map(|line| {
                let (pid, command) = line.trim().split_once(' ')?;
                let (_, rest) = command.split_once(&marker)?;
                let port = rest.split_whitespace().next()?.parse().ok()?;
                let testnet = rest.split_whitespace().any(|a| a == "--testnet");
                Some((pid.parse().ok()?, Some((port, testnet))))
            })
            .collect()
    }
}

#[cfg(windows)]
mod os {
    use super::ProcessIdentity;
    use std::ffi::c_void;
    use std::os::windows::ffi::OsStringExt;
    use std::path::Path;

    type Handle = *mut c_void;

    #[repr(C)]
    #[derive(Default)]
    struct FileTime {
        low: u32,
        high: u32,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn OpenProcess(access: u32, inherit: i32, pid: u32) -> Handle;
        fn CloseHandle(handle: Handle) -> i32;
        fn GetExitCodeProcess(process: Handle, code: *mut u32) -> i32;
        fn GetProcessTimes(
            process: Handle,
            created: *mut FileTime,
            exited: *mut FileTime,
            kernel: *mut FileTime,
            user: *mut FileTime,
        ) -> i32;
        fn QueryFullProcessImageNameW(
            process: Handle,
            flags: u32,
            name: *mut u16,
            size: *mut u32,
        ) -> i32;
        fn TerminateProcess(process: Handle, code: u32) -> i32;
        fn FreeConsole() -> i32;
        fn AttachConsole(pid: u32) -> i32;
        fn GenerateConsoleCtrlEvent(event: u32, process_group: u32) -> i32;
    }

    const PROCESS_TERMINATE: u32 = 0x0001;
    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    const STILL_ACTIVE: u32 = 259;
    const CTRL_BREAK_EVENT: u32 = 1;
    const ATTACH_PARENT_PROCESS: u32 = u32::MAX;

    /// fuegod saves on CTRL_BREAK; `/stop_daemon` alone is refused on mainnet.
    pub fn request_stop(pid: u32) {
        unsafe {
            FreeConsole();
            if AttachConsole(pid) != 0 {
                GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pid);
                FreeConsole();
            }
            AttachConsole(ATTACH_PARENT_PROCESS);
        }
    }

    pub fn force_stop(pid: u32) {
        unsafe {
            let process = OpenProcess(PROCESS_TERMINATE, 0, pid);
            if !process.is_null() {
                TerminateProcess(process, 1);
                CloseHandle(process);
            }
        }
    }

    pub fn identify(pid: u32) -> Option<ProcessIdentity> {
        unsafe {
            let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if process.is_null() {
                return None;
            }
            let identity = describe(process, pid);
            CloseHandle(process);
            identity
        }
    }

    unsafe fn describe(process: Handle, pid: u32) -> Option<ProcessIdentity> {
        let mut code = 0;
        if GetExitCodeProcess(process, &mut code) == 0 || code != STILL_ACTIVE {
            return None;
        }
        let (mut created, mut exited, mut kernel, mut user) = Default::default();
        if GetProcessTimes(process, &mut created, &mut exited, &mut kernel, &mut user) == 0 {
            return None;
        }
        let mut name = vec![0u16; 32768];
        let mut size = name.len() as u32;
        if QueryFullProcessImageNameW(process, 0, name.as_mut_ptr(), &mut size) == 0 {
            return None;
        }
        Some(ProcessIdentity {
            pid,
            exe: std::ffi::OsString::from_wide(&name[..size as usize]).into(),
            started: format!("{}:{}", created.high, created.low),
        })
    }

    #[repr(C)]
    struct UnicodeString {
        length: u16,
        maximum_length: u16,
        buffer: *const u16,
    }

    #[link(name = "ntdll")]
    extern "system" {
        fn NtQueryInformationProcess(
            process: Handle,
            class: u32,
            information: *mut c_void,
            length: u32,
            returned: *mut u32,
        ) -> i32;
    }

    #[link(name = "shell32")]
    extern "system" {
        fn CommandLineToArgvW(command_line: *const u16, count: *mut i32) -> *mut *const u16;
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn K32EnumProcesses(ids: *mut u32, size: u32, needed: *mut u32) -> i32;
        fn LocalFree(memory: *mut c_void) -> *mut c_void;
    }

    const PROCESS_COMMAND_LINE_INFORMATION: u32 = 60;

    fn process_ids() -> Vec<u32> {
        let mut ids = vec![0u32; 16384];
        let mut needed = 0;
        let size = (ids.len() * 4) as u32;
        if unsafe { K32EnumProcesses(ids.as_mut_ptr(), size, &mut needed) } == 0 {
            return Vec::new();
        }
        ids.truncate(needed as usize / 4);
        ids
    }

    unsafe fn command_line(pid: u32) -> Option<Vec<std::ffi::OsString>> {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            return None;
        }
        // u64 storage keeps the returned structure aligned.
        let mut storage = vec![0u64; 16384];
        let mut returned = 0;
        let status = NtQueryInformationProcess(
            process,
            PROCESS_COMMAND_LINE_INFORMATION,
            storage.as_mut_ptr().cast(),
            (storage.len() * 8) as u32,
            &mut returned,
        );
        CloseHandle(process);
        if status < 0 {
            return None;
        }
        let text = &*storage.as_ptr().cast::<UnicodeString>();
        let mut line =
            std::slice::from_raw_parts(text.buffer, usize::from(text.length) / 2).to_vec();
        line.push(0);
        let mut count = 0;
        let parsed = CommandLineToArgvW(line.as_ptr(), &mut count);
        if parsed.is_null() {
            return None;
        }
        let args = (0..count as usize)
            .map(|i| {
                let arg = *parsed.add(i);
                let length = (0..).take_while(|n| *arg.add(*n) != 0).count();
                std::ffi::OsString::from_wide(std::slice::from_raw_parts(arg, length))
            })
            .collect();
        LocalFree(parsed.cast());
        Some(args)
    }

    fn same_path(a: &Path, b: &Path) -> bool {
        let form = |p: &Path| {
            std::fs::canonicalize(p)
                .unwrap_or_else(|_| p.to_path_buf())
                .to_string_lossy()
                .to_lowercase()
        };
        form(a) == form(b)
    }

    pub fn candidates(data_dir: &Path, binary: &Path) -> Vec<(u32, Option<(u16, bool)>)> {
        process_ids()
            .into_iter()
            .filter_map(|pid| {
                let exe = identify(pid)?.exe;
                if !exe.file_name()?.eq_ignore_ascii_case(binary.file_name()?) {
                    return None;
                }
                match unsafe { command_line(pid) }.and_then(|a| super::node_arguments(&a)) {
                    Some((dir, port, testnet)) => {
                        same_path(&dir, data_dir).then_some((pid, Some((port, testnet))))
                    }
                    // Unreadable arguments matter only for our own binary.
                    None => same_path(&exe, binary).then_some((pid, None)),
                }
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_single_confirmed_candidate_is_a_left_over_node() {
        let candidate = |serves| Candidate {
            process: ProcessIdentity {
                pid: 2,
                exe: "fuegod".into(),
                started: "1".into(),
            },
            serves,
        };
        let confirmed = || candidate(Some((1, false)));
        assert!(matches!(choose(vec![]), Orphan::Absent));
        assert!(matches!(choose(vec![confirmed()]), Orphan::Found(_)));
        assert!(matches!(choose(vec![candidate(None)]), Orphan::Unsure(_)));
        assert!(matches!(
            choose(vec![confirmed(), confirmed()]),
            Orphan::Unsure(_)
        ));
    }

    #[cfg(unix)]
    fn adopted_shell(script: &str) -> (Child, Node) {
        let child = Command::new("sh").args(["-c", script]).spawn().unwrap();
        std::thread::sleep(Duration::from_millis(300));
        let node = Node {
            process: NodeProcess::Adopted(identify(child.id()).unwrap()),
            rpc_port: 1,
            testnet: true,
        };
        (child, node)
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_node_that_ignores_the_polite_stop_is_forced_after_the_grace() {
        use std::os::unix::process::ExitStatusExt;
        let (mut child, mut node) =
            adopted_shell("trap '' TERM; while :; do sleep 0.1; done");
        let started = Instant::now();
        node.stop(Duration::from_secs(2)).await;
        assert!(started.elapsed() >= Duration::from_secs(2));
        assert_eq!(child.wait().unwrap().signal(), Some(9));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_reused_pid_is_never_signalled() {
        let (mut child, node) = adopted_shell("sleep 30");
        let NodeProcess::Adopted(mut identity) = node.process else {
            unreachable!()
        };
        identity.started.push('0');
        let mut stale = Node {
            process: NodeProcess::Adopted(identity),
            rpc_port: 1,
            testnet: true,
        };
        stale.stop(Duration::from_secs(1)).await;
        assert!(child.try_wait().unwrap().is_none());
        child.kill().unwrap();
        child.wait().unwrap();
    }
}
