#!/usr/bin/env python3
"""Daemon lifecycle smoke test for a packaged app bundle.

Usage: smoke_daemon_lifecycle.py BUNDLE_DIR [--logs DIR] [--only S1,S2] [--cycles N]
"""
import argparse
import ctypes
import json
import os
import queue
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path

WINDOWS = os.name == "nt"
MACOS = sys.platform == "darwin"
EXE = ".exe" if WINDOWS else ""
PORTS = range(38000, 39000)
LINUX = sys.platform.startswith("linux")
STOP_WAIT_MS = 120000
PID_FILE = "walletd-node.json"
FORCED_EXIT = {True: (1,), False: (-9,)}[WINDOWS]
HEALTH_DEADLINE = 15
NODE_DEADLINE = 90
RESTART_DEADLINE = 60
EXIT_DEADLINE = 130
CLEAN_STOP_MARKER = "*p2pstate*"
PHASES = {"starting", "loading", "syncing", "ready", "degraded", "stopping"}
DIRECT = urllib.request.build_opener(urllib.request.ProxyHandler({}))


class Failure(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Failure(message)


def wait_until(probe, seconds, interval=0.2):
    deadline = time.monotonic() + seconds
    while True:
        value = probe()
        if value or time.monotonic() >= deadline:
            return value
        time.sleep(interval)


def snapshot_linux():
    table = {}
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            stat = Path("/proc", entry, "stat").read_text(errors="replace")
            cmd = Path("/proc", entry, "cmdline").read_bytes()
        except OSError:
            continue
        fields = stat.rsplit(")", 1)[1].split()
        if fields[0] in ("Z", "X"):
            continue
        argv = [a.decode(errors="replace") for a in cmd.split(b"\0") if a]
        table[int(entry)] = (int(fields[1]), int(fields[19]), argv)
    return table


def snapshot_macos():
    out = subprocess.run(
        ["/bin/ps", "-A", "-ww", "-o", "pid=,ppid=,stat=,lstart=,command="],
        capture_output=True, text=True, errors="replace",
        env={"LC_ALL": "C"}, check=True).stdout
    table = {}
    for line in out.splitlines():
        fields = line.split(None, 8)
        if len(fields) < 9 or fields[2].startswith("Z"):
            continue
        started = time.mktime(time.strptime(" ".join(fields[3:8])))
        table[int(fields[0])] = (int(fields[1]), started, fields[8].split())
    return table


def snapshot_windows():
    import ctypes
    from ctypes import wintypes

    class Entry(ctypes.Structure):
        _fields_ = [
            ("dwSize", wintypes.DWORD), ("cntUsage", wintypes.DWORD),
            ("th32ProcessID", wintypes.DWORD),
            ("th32DefaultHeapID", ctypes.c_size_t),
            ("th32ModuleID", wintypes.DWORD), ("cntThreads", wintypes.DWORD),
            ("th32ParentProcessID", wintypes.DWORD),
            ("pcPriClassBase", wintypes.LONG), ("dwFlags", wintypes.DWORD),
            ("szExeFile", wintypes.WCHAR * 260)]

    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
    kernel.OpenProcess.restype = wintypes.HANDLE
    for name in ("Process32FirstW", "Process32NextW"):
        getattr(kernel, name).argtypes = [wintypes.HANDLE, ctypes.POINTER(Entry)]
    kernel.GetProcessTimes.argtypes = [wintypes.HANDLE] + [
        ctypes.POINTER(wintypes.FILETIME)] * 4
    kernel.GetExitCodeProcess.argtypes = [
        wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]

    def started_at(pid):
        handle = kernel.OpenProcess(0x1000, False, pid)
        if not handle:
            return None
        try:
            times = [wintypes.FILETIME() for _ in range(4)]
            code = wintypes.DWORD()
            if not kernel.GetProcessTimes(handle, *map(ctypes.byref, times)):
                return None
            if (kernel.GetExitCodeProcess(handle, ctypes.byref(code))
                    and code.value != 259):
                return None
            return (times[0].dwHighDateTime << 32) | times[0].dwLowDateTime
        finally:
            kernel.CloseHandle(handle)

    snap = kernel.CreateToolhelp32Snapshot(0x2, 0)
    table = {}
    entry = Entry()
    entry.dwSize = ctypes.sizeof(Entry)
    more = kernel.Process32FirstW(snap, ctypes.byref(entry))
    while more:
        started = started_at(entry.th32ProcessID)
        if started is not None:
            table[entry.th32ProcessID] = (
                entry.th32ParentProcessID, started, [entry.szExeFile])
        more = kernel.Process32NextW(snap, ctypes.byref(entry))
    kernel.CloseHandle(snap)
    return table


snapshot = snapshot_windows if WINDOWS else snapshot_macos if MACOS else snapshot_linux


def is_node(argv):
    return any(os.path.basename(a).lower() in ("fuegod", "fuegod.exe")
               for a in argv[:2])


class Tracker:
    """Follows the processes this script started, and their descendants."""

    def __init__(self):
        self.owned = {}
        self.lock = threading.Lock()
        self.stopped = threading.Event()
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _run(self):
        while not self.stopped.is_set():
            self.scan()
            self.stopped.wait(0.25 if not MACOS else 0.4)

    def adopt(self, pid):
        entry = wait_until(lambda: snapshot().get(pid), 2, 0.05)
        if entry:
            with self.lock:
                self.owned[pid] = (entry[1], entry[2])

    def scan(self):
        table = snapshot()
        with self.lock:
            grew = True
            while grew:
                grew = False
                for pid, (ppid, started, argv) in table.items():
                    parent = self.owned.get(ppid)
                    known = self.owned.get(pid)
                    if known and known[0] == started:
                        if known[1] != argv:
                            self.owned[pid] = (started, argv)
                        continue
                    live_parent = table.get(ppid)
                    if (parent and live_parent and live_parent[1] == parent[0]
                            and started >= parent[0]):
                        self.owned[pid] = (started, argv)
                        grew = True
            return {pid: argv for pid, (started, argv) in self.owned.items()
                    if pid in table and table[pid][1] == started}

    def nodes(self):
        return sorted(pid for pid, argv in self.scan().items() if is_node(argv))

    def kill(self, pid):
        if pid not in self.scan():
            return False
        try:
            os.kill(pid, signal.SIGTERM if WINDOWS else signal.SIGKILL)
        except OSError:
            return False
        return True

    def kill_all(self):
        for _ in range(3):
            alive = self.scan()
            if not alive:
                return
            for pid in alive:
                self.kill(pid)
            time.sleep(0.5)

    def close(self):
        self.kill_all()
        self.stopped.set()
        self.thread.join()


class ProxyTrap:
    """Records and refuses every outbound request that honours proxy variables."""

    def __init__(self, port):
        self.hits = []
        self.server = socket.socket()
        self.server.bind(("127.0.0.1", port))
        self.server.listen(16)
        self.url = "http://127.0.0.1:%d" % port
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        while True:
            try:
                conn, _ = self.server.accept()
            except OSError:
                return
            with conn:
                conn.settimeout(2)
                try:
                    line = conn.recv(4096).split(b"\r\n", 1)[0]
                    self.hits.append(line.decode(errors="replace"))
                    conn.sendall(b"HTTP/1.1 403 Forbidden\r\n"
                                 b"Content-Length: 0\r\n"
                                 b"Connection: close\r\n\r\n")
                except OSError:
                    self.hits.append("(connection without a request)")

    def close(self):
        self.server.close()


def bind_listener(port):
    sock = socket.socket()
    try:
        if not WINDOWS:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        else:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        sock.bind(("127.0.0.1", port))
        sock.listen(16)
    except OSError:
        sock.close()
        return None
    return sock


def port_is_free(port):
    sock = bind_listener(port)
    if sock:
        sock.close()
    return sock is not None


class PortPool:
    def __init__(self):
        self.next = PORTS.start + os.getpid() % 500

    def take(self, span=1):
        for _ in range(len(PORTS)):
            if self.next + span > PORTS.stop:
                self.next = PORTS.start
            block = range(self.next, self.next + span)
            self.next += span
            if all(port_is_free(p) for p in block):
                return block.start
        raise Failure("no free test port in %d-%d" % (PORTS.start, PORTS.stop))


def adopt_orphans():
    """Lets this script collect the exit status of a node that outlives its host."""
    if LINUX:
        ctypes.CDLL(None).prctl(36, 1, 0, 0, 0)


class ExitWatch:
    """How a process ended: an exit code, -signal, or None where the OS hides it."""

    def __init__(self, pid):
        self.pid = pid
        self.code = None
        self.handle = None
        if WINDOWS:
            self.kernel = ctypes.WinDLL("kernel32")
            self.kernel.OpenProcess.restype = ctypes.c_void_p
            self.handle = self.kernel.OpenProcess(0x1000, False, pid)

    def status(self):
        if WINDOWS:
            code = ctypes.c_ulong()
            if (self.handle and self.kernel.GetExitCodeProcess(
                    ctypes.c_void_p(self.handle), ctypes.byref(code))
                    and code.value != 259):
                self.code = code.value
        elif LINUX and self.code is None:
            try:
                pid, raw = os.waitpid(self.pid, os.WNOHANG)
            except ChildProcessError:
                return None
            if pid:
                self.code = (-os.WTERMSIG(raw) if os.WIFSIGNALED(raw)
                             else os.WEXITSTATUS(raw))
        return self.code


def set_frozen(pid, frozen):
    if not WINDOWS:
        os.kill(pid, signal.SIGSTOP if frozen else signal.SIGCONT)
        return
    kernel = ctypes.WinDLL("kernel32")
    kernel.OpenProcess.restype = ctypes.c_void_p
    handle = ctypes.c_void_p(kernel.OpenProcess(0x0800, False, pid))
    require(handle.value, "could not open the node to suspend it")
    ntdll = ctypes.WinDLL("ntdll")
    call = ntdll.NtSuspendProcess if frozen else ntdll.NtResumeProcess
    require(call(handle) == 0, "could not suspend or resume the node")
    kernel.CloseHandle(handle)


def library_path(bundle):
    if MACOS:
        return bundle / "Contents" / "Frameworks" / "libfuego_ffi.dylib"
    if WINDOWS:
        return bundle / "libfuego_ffi.dll"
    return bundle / "lib" / "libfuego_ffi.so"


def node_path(bundle):
    folder = bundle / "Contents" / "MacOS" if MACOS else bundle
    return folder / ("fuegod" + EXE)


def host_main():
    """Stands in for the app: loads the packaged library and obeys its parent."""
    spec = json.loads(sys.stdin.readline())
    library = ctypes.CDLL(spec["library"])
    library.fuego_string_free.argtypes = [ctypes.c_void_p]

    def call(name, *args, argtypes=()):
        function = getattr(library, name)
        function.restype = ctypes.c_void_p
        function.argtypes = list(argtypes)
        pointer = function(*args)
        try:
            reply = ctypes.string_at(pointer).decode()
        finally:
            library.fuego_string_free(pointer)
        print("@" + reply, flush=True)

    if spec.get("ignore_term"):
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    call("fuego_walletd_start", json.dumps(spec["config"]).encode(),
         argtypes=[ctypes.c_char_p])
    for line in sys.stdin:
        command = line.split()
        if command[0] == "exit":
            break
        if command[0] == "stop":
            call("fuego_walletd_stop", int(command[1]),
                 argtypes=[ctypes.c_uint64])


class Host:
    """One run of the app."""

    def __init__(self, stack, ignore_term=False):
        self.opened_at = time.monotonic()
        with open(stack.log_file(), "wb") as log:
            self.proc = subprocess.Popen(
                [sys.executable, str(Path(__file__).resolve()), "--host"],
                env=stack.env(), cwd=stack.root, stdin=subprocess.PIPE,
                stdout=subprocess.PIPE, stderr=log, text=True,
                encoding="utf-8", errors="replace")
        stack.tracker.adopt(self.proc.pid)
        stack.hosts.append(self)
        self.replies = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        self.send(json.dumps({"library": str(library_path(stack.bundle)),
                              "config": stack.config(),
                              "ignore_term": ignore_term}))
        reply = self.reply(HEALTH_DEADLINE, "start")
        require(reply.get("ok"), "start failed: %s" % reply.get("error"))
        self.port, self.token = reply["port"], reply["token"]

    def _read(self):
        for line in self.proc.stdout:
            if line.startswith("@"):
                self.replies.put(json.loads(line[1:]))
        self.replies.put(None)

    def send(self, line):
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()

    def reply(self, seconds, what):
        try:
            reply = self.replies.get(timeout=seconds)
        except queue.Empty:
            raise Failure("%s did not return within %d s" % (what, seconds))
        if reply is None:
            raise Failure("the host died during %s (code %s)"
                          % (what, self.proc.wait(5)))
        return reply

    def stop(self, wait_ms=STOP_WAIT_MS):
        self.send("stop %d" % wait_ms)
        reply = self.reply(wait_ms // 1000 + 10, "stop(%d)" % wait_ms)
        require(reply.get("ok"), "stop failed: %s" % reply.get("error"))
        return reply

    def exit(self):
        self.send("exit")
        code = self.proc.wait(20)
        require(code == 0, "host exited with code %s" % code)

    def kill(self):
        self.proc.kill()
        self.proc.wait(10)


class Stack:
    """One isolated install: bundle copy, data directory, ports and processes."""

    def __init__(self, name, bundle, logs, ports):
        self.logs = logs / name
        self.logs.mkdir(parents=True, exist_ok=True)
        self.root = Path(tempfile.mkdtemp(prefix="fuego-smoke-")).resolve()
        self.bundle = self.root / "bundle"
        shutil.copytree(bundle, self.bundle, symlinks=True)
        self.fuegod = node_path(self.bundle)
        self.home = self.root / "home"
        for sub in ("AppData/Local", "AppData/Roaming", ".local/share",
                    ".config", "Library/Application Support"):
            (self.home / sub).mkdir(parents=True)
        self.data = self.home / "Library" / "Application Support" / "wallet"
        self.node_data = self.data / "fuegod"
        self.node_data.mkdir(parents=True)
        self.daemon_port = ports.take(21)
        self.p2p_port = ports.take(21)
        conf = ["add-exclusive-node=127.0.0.1:1", "p2p-bind-ip=127.0.0.1",
                "hide-my-port=1"]
        (self.node_data / "fuego.conf").write_text("\n".join(conf) + "\n")
        self.trap = ProxyTrap(ports.take())
        self.tracker = Tracker()
        self.hosts = []
        self.host = None
        self.logged = 0

    def config(self):
        return {"data_dir": str(self.data), "mode": "local", "testnet": True,
                "fuegod_path": str(self.fuegod), "rpc_port": self.daemon_port,
                "p2p_port": self.p2p_port}

    def env(self):
        env = {k: v for k, v in os.environ.items()
               if not k.upper().startswith(("FUEGO_", "XDG_"))
               and not k.upper().endswith("_PROXY")}
        home = str(self.home)
        env.update(HOME=home, USERPROFILE=home,
                   APPDATA=str(self.home / "AppData" / "Roaming"),
                   LOCALAPPDATA=str(self.home / "AppData" / "Local"),
                   XDG_DATA_HOME=str(self.home / ".local" / "share"),
                   XDG_CONFIG_HOME=str(self.home / ".config"),
                   NO_PROXY="127.0.0.1,localhost", RUST_LOG="info",
                   HTTP_PROXY=self.trap.url, HTTPS_PROXY=self.trap.url,
                   ALL_PROXY=self.trap.url)
        if WINDOWS:
            system = os.environ.get("SystemRoot", r"C:\Windows")
            env["PATH"] = os.pathsep.join([system + r"\System32", system])
        else:
            env["PATH"] = "/usr/bin:/bin"
            env.update(http_proxy=self.trap.url, https_proxy=self.trap.url,
                       no_proxy="127.0.0.1,localhost")
        return env

    def log_file(self):
        self.logged += 1
        return self.logs / ("host-%02d.log" % self.logged)

    def open(self):
        self.host = Host(self)
        reply = wait_until(self.health, max(
            0.1, HEALTH_DEADLINE - (time.monotonic() - self.host.opened_at)))
        require(reply, "walletd did not answer /health within %d s"
                % HEALTH_DEADLINE)
        require(reply.get("contract") == 1,
                "health reply has no contract 1: %s" % sorted(reply))
        require(reply.get("phase") in PHASES - {"stopping"},
                "unexpected phase %r" % reply.get("phase"))
        require(isinstance(reply.get("node"), dict), "health reply has no node")
        return self.host

    def get_json(self, port, path, token=None, timeout=2):
        headers = {"Authorization": "Bearer " + token} if token else {}
        request = urllib.request.Request(
            "http://127.0.0.1:%d%s" % (port, path), headers=headers)
        try:
            with DIRECT.open(request, timeout=timeout) as reply:
                return json.load(reply)
        except (OSError, ValueError):
            return None

    def health(self):
        return self.get_json(self.host.port, "/health", self.host.token)

    def node_field(self, key):
        return ((self.health() or {}).get("node") or {}).get(key)

    def node_info(self):
        return self.get_json(self.node_field("rpc_port") or self.daemon_port,
                             "/getinfo")

    def expect_node(self):
        info = wait_until(
            lambda: self.tracker.nodes() and self.node_info(), NODE_DEADLINE)
        require(info, "no node process answering RPC within %d s"
                % NODE_DEADLINE)
        nodes = self.tracker.nodes()
        require(len(nodes) == 1, "expected one node process, found %s" % nodes)
        peers = (info.get("outgoing_connections_count", 0)
                 + info.get("incoming_connections_count", 0))
        require(peers == 0, "node is not isolated: %d peer connections" % peers)
        require(any(p.name != "fuego.conf" and not p.name.startswith("walletd-")
                    for p in self.node_data.iterdir()),
                "isolation failed: node wrote nothing in the temporary data dir")
        require(wait_until(lambda: self.node_field("running") is True, 10),
                "health does not report the node as running")
        # fuegod installs its stop handler just after the RPC server is up.
        time.sleep(1)
        return nodes[0]

    def forget_clean_stop(self):
        for path in self.node_data.glob(CLEAN_STOP_MARKER):
            path.unlink()

    def expect_clean_end(self, watch, what):
        """fuegod writes its peer state as the last step of an orderly exit."""
        require(any(self.node_data.glob(CLEAN_STOP_MARKER)),
                "%s: fuegod ended without finishing its shutdown (no %s)"
                % (what, CLEAN_STOP_MARKER))
        status = watch.status()
        require(status in (None, 0),
                "%s: fuegod ended with status %s" % (what, status))
        print("  %s: fuegod saved its state, exit status %s"
              % (what, "not observable" if status is None else status),
              flush=True)

    def expect_nothing_left(self, what):
        def only_hosts():
            alive = self.tracker.scan()
            running = {h.proc.pid for h in self.hosts if h.proc.poll() is None}
            return all(pid in running for pid in alive)

        if not wait_until(only_hosts, EXIT_DEADLINE, 0.3):
            left = ["%d %s" % (pid, os.path.basename(argv[0]))
                    for pid, argv in self.tracker.scan().items()]
            raise Failure("%s: still running after %d s: %s"
                          % (what, EXIT_DEADLINE, ", ".join(left)))
        require(wait_until(lambda: port_is_free(self.daemon_port), 5),
                "%s: node port %d is still in use" % (what, self.daemon_port))

    def close(self, host, what="close"):
        reply = host.stop()
        require(reply.get("node_stopped") is True,
                "%s: stop reports the node still running" % what)
        require(not self.tracker.nodes(), "%s: a node process survived stop: %s"
                % (what, self.tracker.nodes()))
        host.exit()
        self.expect_nothing_left(what)

    def kill_and_expect_return(self):
        old = self.expect_node()
        require(self.tracker.kill(old), "could not kill the node")
        back = wait_until(
            lambda: [p for p in self.tracker.nodes() if p != old]
            and self.node_info(), RESTART_DEADLINE)
        require(back, "node did not return within %d s of being killed"
                % RESTART_DEADLINE)

    def print_log_tails(self, lines=25):
        """The job log is the only record where artifacts cannot be fetched."""
        for log in sorted(self.logs.glob("*.log"))[-4:]:
            tail = log.read_text(errors="replace").splitlines()[-lines:]
            print("  --- %s ---" % log.name)
            for line in tail:
                print("  " + line[:200].encode("ascii", "replace").decode())

    def dispose(self):
        self.tracker.close()
        for host in self.hosts:
            try:
                host.proc.wait(5)
            except subprocess.TimeoutExpired:
                pass
        self.trap.close()
        for folder, prefix in ((self.fuegod.parent, "bundle"),
                               (self.node_data, "data")):
            for log in folder.glob("*.log"):
                shutil.copy(log, self.logs / ("%s-%s" % (prefix, log.name)))
        (self.logs / "proxy-requests.txt").write_text("\n".join(self.trap.hits))
        shutil.rmtree(self.root, ignore_errors=True)


def s1_open_close(stack, args):
    for cycle in range(1, args.cycles + 1):
        try:
            host = stack.open()
            if cycle % 2:
                node = stack.expect_node()
                watch = ExitWatch(node)
                stack.forget_clean_stop()
                stack.close(host)
                stack.expect_clean_end(watch, "cycle %d" % cycle)
            else:
                stack.close(host, "close during start")
        except Failure as failure:
            raise Failure("cycle %d of %d: %s" % (cycle, args.cycles, failure))


def s2_node_killed(stack, args):
    host = stack.open()
    for _ in range(2):
        stack.kill_and_expect_return()
    require(wait_until(lambda: (stack.node_field("restarts") or 0) >= 2, 10),
            "health did not count two restarts")
    require((stack.node_field("consecutive_failures") or 0) >= 2,
            "health did not count two consecutive failures")
    stack.close(host)


def s3_host_killed(stack, args):
    first = stack.open()
    orphan = stack.expect_node()
    watch = ExitWatch(orphan)
    first.kill()
    time.sleep(2)
    require(orphan in stack.tracker.nodes(),
            "the node died with the host (status %s)" % watch.status())
    second = stack.open()
    time.sleep(5)
    node = stack.expect_node()
    require(node == orphan, "the running node was replaced instead of adopted "
            "(status of the old one: %s)" % watch.status())
    require(watch.status() is None, "the adopted node has ended")
    stack.forget_clean_stop()
    stack.close(second, "stop of the adopted node")
    stack.expect_clean_end(watch, "adopted node")


def s4_ports_taken(stack, args):
    blockers = [bind_listener(p) for p in (stack.daemon_port, stack.p2p_port)]
    require(all(blockers), "could not occupy the node ports")
    try:
        host = stack.open()

        def moved():
            port = stack.node_field("rpc_port")
            return (port if isinstance(port, int)
                    and stack.daemon_port < port <= stack.daemon_port + 20
                    else None)

        port = wait_until(moved, NODE_DEADLINE)
        require(port, "walletd did not move off the taken RPC port %d, "
                "node.rpc_port is %r"
                % (stack.daemon_port, stack.node_field("rpc_port")))
        stack.expect_node()
        require(stack.host.stop().get("node_stopped") is True,
                "stop reports the node still running")
        host.exit()
        require(wait_until(lambda: port_is_free(port), 10),
                "node port %d is still in use" % port)
        require(not stack.tracker.nodes(), "a node process is left")
    finally:
        for blocker in blockers:
            if blocker:
                blocker.close()


def s5_host_closes(stack, args):
    host = stack.open()
    node = stack.expect_node()
    watch = ExitWatch(node)
    stack.forget_clean_stop()
    reply = host.stop(500)
    host.exit()
    if reply.get("node_stopped"):
        print("  note: fuegod ended within 500 ms, before the host left",
              flush=True)
    stack.expect_nothing_left("host closed")
    stack.expect_clean_end(watch, "host closed")


def s6_node_missing(stack, args):
    require(stack.fuegod.is_file(), "bundle has no fuegod to remove")
    stack.fuegod.unlink()

    def daemon_files():
        return {str(p) for p in stack.root.rglob("*")
                if p.name.lower() in ("fuegod", "fuegod.exe", "walletd",
                                      "walletd.exe")
                and p.is_file()}

    before = daemon_files()
    host = stack.open()
    time.sleep(15)
    reply = stack.health() or {}
    problems = []
    if stack.trap.hits:
        problems.append("network request attempted: %s" % stack.trap.hits[0])
    added = daemon_files() - before
    if added:
        problems.append("binaries appeared: %s" % sorted(added))
    if stack.tracker.nodes():
        problems.append("a node process is running")
    node = reply.get("node") or {}
    if "missing" not in str(node.get("last_error") or ""):
        problems.append("health does not name the fault, last_error is %r"
                        % node.get("last_error"))
    if reply.get("phase") != "degraded":
        problems.append("phase is %r, not degraded" % reply.get("phase"))
    require(not problems, "; ".join(problems))
    stack.close(host)


def s7_stop_during_load(stack, args):
    """A node frozen while loading stands for a chain load of any length.

    macOS kills even a stopped process on a SIGTERM it does not handle, which
    a loading fuegod does not. There the node inherits an ignored SIGTERM, so
    that only a forced kill can end it, and the next launch must adopt it.
    """
    host = stack.host = Host(stack, ignore_term=MACOS)
    found = wait_until(stack.tracker.nodes, 30, 0.02)
    require(found, "no node process appeared")
    node = found[0]
    watch = ExitWatch(node)
    set_frozen(node, True)
    try:
        phase = (stack.health() or {}).get("phase")
        require(phase in ("starting", "loading"),
                "node was not caught during its load, phase %r" % phase)
        began = time.monotonic()
        reply = host.stop(2000)
        took = time.monotonic() - began
        require(took < 8, "stop(2000) took %.1f s" % took)
        require(reply.get("node_stopped") is False,
                "stop claims a frozen node stopped")
        time.sleep(3)
        require(node in stack.tracker.nodes(),
                "the loading node was force-killed (status %s)"
                % watch.status())
        if LINUX:
            host.exit()
        set_frozen(node, False)
        if MACOS:
            host.exit()
            second = stack.open()
            require(stack.expect_node() == node,
                    "the loading node left behind was not adopted")
            stack.forget_clean_stop()
            stack.close(second, "stop of the node left loading")
            stack.expect_clean_end(watch, "node left loading")
            return
    except BaseException:
        stack.tracker.kill(node)
        raise

    def ended():
        watch.status()
        return node not in stack.tracker.nodes()

    require(wait_until(ended, EXIT_DEADLINE),
            "the node ignored the stop request after its load")
    status = watch.status()
    require(status not in FORCED_EXIT, "the node was force-killed: %s" % status)
    print("  loading node survived stop, then ended with status %s"
          % ("not observable" if status is None else status), flush=True)
    if not LINUX:
        host.exit()
    stack.expect_nothing_left("stop during load")


def s8_pid_file_lost(stack, args):
    first = stack.open()
    orphan = stack.expect_node()
    record = stack.node_data / PID_FILE
    require(record.is_file(), "no pid file at %s" % record.name)
    record.unlink()
    first.kill()
    time.sleep(2)
    require(orphan in stack.tracker.nodes(), "the node died with the host")
    second = stack.open()
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        nodes = stack.tracker.nodes()
        require(len(nodes) <= 1,
                "two nodes run on one data directory: %s" % nodes)
        time.sleep(0.2)
    stack.expect_node()
    stack.close(second)


SCENARIOS = {
    "S1": (s1_open_close, "open and close cycles"),
    "S2": (s2_node_killed, "node force-killed"),
    "S3": (s3_host_killed, "app force-killed, then reopened"),
    "S4": (s4_ports_taken, "node ports taken by another program"),
    "S5": (s5_host_closes, "app closes while the node is still saving"),
    "S6": (s6_node_missing, "fuegod missing from the bundle"),
    "S7": (s7_stop_during_load, "stop during a slow chain load"),
    "S8": (s8_pid_file_lost, "pid file lost and app force-killed"),
}


def main():
    if sys.argv[1:2] == ["--host"]:
        host_main()
        return 0
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--logs", type=Path, default=Path("smoke-logs"))
    parser.add_argument("--only", default=",".join(SCENARIOS))
    parser.add_argument("--cycles", type=int, default=20)
    args = parser.parse_args()
    bundle = args.bundle.resolve()
    for path in (library_path(bundle), node_path(bundle)):
        if not path.is_file():
            parser.error("bundle has no %s" % path)
    wanted = args.only.split(",")
    unknown = [n for n in wanted if n not in SCENARIOS]
    if unknown or args.cycles < 2:
        parser.error("unknown scenarios %s or fewer than 2 cycles" % unknown)

    logs = args.logs.resolve()
    logs.mkdir(parents=True, exist_ok=True)
    adopt_orphans()
    ports = PortPool()
    results = []
    for name in wanted:
        run, title = SCENARIOS[name]
        started = time.monotonic()
        stack = None
        verdict = "FAIL: interrupted"
        try:
            stack = Stack(name, bundle, logs, ports)
            run(stack, args)
            verdict = "PASS"
        except Exception as error:
            verdict = "FAIL: %s%s" % (
                "" if isinstance(error, Failure) else type(error).__name__ + " ",
                error)
        finally:
            if stack:
                stack.dispose()
                if verdict != "PASS":
                    stack.print_log_tails()
        results.append("%s %s (%.0f s) %s" % (
            name, title, time.monotonic() - started, verdict))
        print(results[-1], flush=True)
    (logs / "summary.txt").write_text("\n".join(results) + "\n")
    return 1 if any(" FAIL: " in r for r in results) else 0


if __name__ == "__main__":
    sys.exit(main())
