#!/usr/bin/env python3
"""Daemon lifecycle smoke test for a packaged app bundle.

Usage: smoke_daemon_lifecycle.py BUNDLE_DIR [--logs DIR] [--only S1,S2] [--cycles N]
"""
import argparse
import json
import os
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
TESTNET_P2P_PORTS = (10808, 20808)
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


def data_dir_for(home):
    if WINDOWS:
        return home / "AppData" / "Local" / "usexfg" / "fuego-wallet" / "data"
    if MACOS:
        return home / "Library" / "Application Support" / "org.usexfg.fuego-wallet"
    return home / ".local" / "share" / "fuego-wallet"


def binary_dir(bundle):
    macos = bundle / "Contents" / "MacOS"
    return macos if macos.is_dir() else bundle


class Stack:
    """One isolated install: bundle copy, home directory, ports and processes."""

    def __init__(self, name, bundle, logs, ports, pin_p2p=True):
        self.name = name
        self.logs = logs / name
        self.logs.mkdir(parents=True, exist_ok=True)
        self.root = Path(tempfile.mkdtemp(prefix="fuego-smoke-")).resolve()
        self.bundle = self.root / "bundle"
        shutil.copytree(bundle, self.bundle, symlinks=True)
        self.bin = binary_dir(self.bundle)
        self.home = self.root / "home"
        for sub in ("AppData/Local", "AppData/Roaming", ".local/share",
                    ".config", "Library/Application Support"):
            (self.home / sub).mkdir(parents=True)
        self.data = data_dir_for(self.home)
        self.node_data = self.data / "fuegod"
        self.node_data.mkdir(parents=True)
        self.http_port = ports.take()
        self.daemon_port = ports.take(21)
        conf = ["add-exclusive-node=127.0.0.1:1", "p2p-bind-ip=127.0.0.1",
                "hide-my-port=1"]
        if pin_p2p:
            conf.append("p2p-bind-port=%d" % ports.take(21))
        (self.node_data / "fuego.conf").write_text("\n".join(conf) + "\n")
        self.token = os.urandom(24).hex()
        self.token_file = self.root / "token"
        self.token_file.write_text(self.token)
        os.chmod(self.token_file, 0o600)
        self.trap = ProxyTrap(ports.take())
        self.tracker = Tracker()
        self.procs = []
        help_text = subprocess.run(
            [str(self.walletd_path()), "serve", "--help"], env=self.env(),
            cwd=self.root, capture_output=True, text=True,
            errors="replace", timeout=30).stdout
        self.has_exit_with_parent = "--exit-with-parent" in help_text

    def walletd_path(self):
        return self.bin / ("fuego_walletd" + EXE)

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

    def command(self):
        cmd = [str(self.walletd_path()), "-P", str(self.http_port), "serve",
               "--daemon-host", "127.0.0.1",
               "--daemon-port", str(self.daemon_port),
               "--await-wallet", "--testnet", "--local",
               "--auth-token-file", str(self.token_file), "--no-swapd"]
        if self.has_exit_with_parent:
            cmd.append("--exit-with-parent")
        return cmd

    def log_file(self):
        return self.logs / ("walletd-%02d.log" % (len(self.procs) + 1))

    def open(self):
        with open(self.log_file(), "wb") as log:
            proc = subprocess.Popen(
                self.command(), env=self.env(), cwd=self.root,
                stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT)
        self.tracker.adopt(proc.pid)
        self.procs.append(proc)
        proc.opened_at = time.monotonic()
        return proc

    def get_json(self, port, path, timeout=2):
        request = urllib.request.Request(
            "http://127.0.0.1:%d%s" % (port, path),
            headers={"Authorization": "Bearer " + self.token})
        try:
            with DIRECT.open(request, timeout=timeout) as reply:
                return json.load(reply)
        except (OSError, ValueError):
            return None

    def health(self):
        return self.get_json(self.http_port, "/health")

    def node_field(self, key):
        node = (self.health() or {}).get("node")
        return node.get(key) if isinstance(node, dict) else None

    def expect_health(self, proc):
        left = max(0.1, HEALTH_DEADLINE - (time.monotonic() - proc.opened_at))
        reply = wait_until(
            lambda: self.health() if proc.poll() is None else {"exited": True},
            left)
        require(reply, "walletd did not answer /health within %d s"
                % HEALTH_DEADLINE)
        require(proc.poll() is None,
                "walletd exited with code %s on start" % proc.poll())
        return reply

    def require_contract(self, reply):
        require(reply.get("contract") == 1,
                "health reply has no contract 1: %s" % sorted(reply))
        require(reply.get("phase") in PHASES - {"stopping"},
                "unexpected phase %r" % reply.get("phase"))
        require(isinstance(reply.get("node"), dict), "health reply has no node")

    def node_port(self):
        port = self.node_field("rpc_port")
        return port if isinstance(port, int) and port else self.daemon_port

    def node_info(self):
        return self.get_json(self.node_port(), "/getinfo")

    def expect_node(self, seconds=NODE_DEADLINE):
        info = wait_until(
            lambda: self.tracker.nodes() and self.node_info(), seconds)
        require(info, "no node process answering RPC within %d s" % seconds)
        nodes = self.tracker.nodes()
        require(len(nodes) == 1, "expected one node process, found %s" % nodes)
        peers = (info.get("outgoing_connections_count", 0)
                 + info.get("incoming_connections_count", 0))
        require(peers == 0, "node is not isolated: %d peer connections" % peers)
        require(any(p.name != "fuego.conf" for p in self.node_data.iterdir()),
                "isolation failed: node wrote nothing in the temporary data dir")
        return nodes[0]

    def expect_running_reported(self):
        if (self.health() or {}).get("contract") == 1:
            require(wait_until(lambda: self.node_field("running") is True, 10),
                    "health does not report the node as running")

    def forget_clean_stop(self):
        for path in self.node_data.glob(CLEAN_STOP_MARKER):
            path.unlink()

    def stopped_cleanly(self):
        return any(self.node_data.glob(CLEAN_STOP_MARKER))

    def expect_nothing_left(self, what):
        if wait_until(lambda: not self.tracker.scan(), EXIT_DEADLINE, 0.3):
            require(wait_until(lambda: port_is_free(self.daemon_port), 5),
                    "%s: node port %d is still in use" % (what, self.daemon_port))
            return
        left = ["%d %s" % (pid, os.path.basename(argv[0]))
                for pid, argv in self.tracker.scan().items()]
        raise Failure("%s: still running after %d s: %s"
                      % (what, EXIT_DEADLINE, ", ".join(left)))

    def close(self, proc, what="close"):
        proc.stdin.close()
        if not self.has_exit_with_parent:
            try:
                proc.wait(10)
            except subprocess.TimeoutExpired:
                raise Failure(
                    "%s: walletd has no --exit-with-parent and survived the "
                    "closed stdin" % what)
        self.expect_nothing_left(what)
        proc.wait(5)

    def kill_and_expect_return(self):
        old = self.expect_node()
        require(self.tracker.kill(old), "could not kill the node")
        back = wait_until(
            lambda: [p for p in self.tracker.nodes() if p != old]
            and self.node_info(), RESTART_DEADLINE)
        require(back, "node did not return within %d s of being killed"
                % RESTART_DEADLINE)

    def dispose(self):
        self.tracker.close()
        for proc in self.procs:
            try:
                proc.wait(5)
            except subprocess.TimeoutExpired:
                pass
        self.trap.close()
        for folder, prefix in ((self.bin, "bundle"), (self.node_data, "data")):
            for log in folder.glob("*.log"):
                shutil.copy(log, self.logs / ("%s-%s" % (prefix, log.name)))
        (self.logs / "proxy-requests.txt").write_text("\n".join(self.trap.hits))
        shutil.rmtree(self.root, ignore_errors=True)


def s1_open_close(stack, args):
    for cycle in range(1, args.cycles + 1):
        try:
            proc = stack.open()
            stack.require_contract(stack.expect_health(proc))
            if cycle % 2:
                stack.expect_node()
                stack.expect_running_reported()
            stack.close(proc)
        except Failure as failure:
            raise Failure("cycle %d of %d: %s" % (cycle, args.cycles, failure))


def s2_node_killed(stack, args):
    proc = stack.open()
    stack.expect_health(proc)
    for _ in range(2):
        stack.kill_and_expect_return()
    stack.expect_running_reported()
    if (stack.health() or {}).get("contract") == 1:
        require(wait_until(lambda: (stack.node_field("restarts") or 0) >= 2, 10),
                "health did not count two restarts")
    stack.close(proc)


def s3_walletd_killed(stack, args):
    first = stack.open()
    stack.expect_health(first)
    orphan = stack.expect_node()
    stack.forget_clean_stop()
    first.kill()
    first.wait(10)
    time.sleep(1)
    orphan_survived = orphan in stack.tracker.nodes()
    second = stack.open()
    stack.expect_health(second)
    time.sleep(5)
    node = stack.expect_node()
    if orphan_survived and node != orphan:
        require(stack.stopped_cleanly(),
                "the orphaned node was replaced without a clean stop")
    stack.expect_running_reported()
    stack.kill_and_expect_return()
    stack.close(second)


def s4_ports_taken(stack, args):
    blockers = [bind_listener(stack.daemon_port)]
    require(blockers[0], "could not occupy the RPC port")
    for port in TESTNET_P2P_PORTS:
        sock = bind_listener(port)
        require(sock, "could not occupy P2P port %d" % port)
        blockers.append(sock)
    try:
        proc = stack.open()
        stack.require_contract(stack.expect_health(proc))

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
        stack.expect_running_reported()
        for blocker in blockers:
            require(blocker.fileno() >= 0, "a blocking listener was closed")
        proc.stdin.close()
        require(wait_until(lambda: not stack.tracker.scan(), EXIT_DEADLINE),
                "processes left after close")
        require(wait_until(lambda: port_is_free(port), 5),
                "node port %d is still in use" % port)
    finally:
        for blocker in blockers:
            blocker.close()


def parent_helper(spec_file):
    spec = json.loads(Path(spec_file).read_text())
    with open(spec["log"], "wb") as log:
        child = subprocess.Popen(
            spec["cmd"], env=spec["env"], cwd=spec["cwd"],
            stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT)
    while child.poll() is None:
        time.sleep(0.2)


def s5_parent_dies(stack, args):
    spec = stack.root / "parent.json"
    spec.write_text(json.dumps({
        "cmd": stack.command(), "env": stack.env(), "cwd": str(stack.root),
        "log": str(stack.log_file())}))
    helper = subprocess.Popen(
        [sys.executable, str(Path(__file__).resolve()),
         "--parent-helper", str(spec)])
    stack.tracker.adopt(helper.pid)
    stack.procs.append(helper)
    require(wait_until(stack.health, HEALTH_DEADLINE),
            "walletd did not answer /health within %d s" % HEALTH_DEADLINE)
    stack.expect_node()
    time.sleep(2)
    stack.forget_clean_stop()
    helper.kill()
    helper.wait(10)
    stack.expect_nothing_left("parent killed")
    require(stack.stopped_cleanly(),
            "the node exited without a clean stop (no %s written)"
            % CLEAN_STOP_MARKER)


def s6_node_missing(stack, args):
    fuegod = stack.bin / ("fuegod" + EXE)
    require(fuegod.is_file(), "bundle has no fuegod to remove")
    fuegod.unlink()

    def daemon_files():
        return {str(p) for p in stack.root.rglob("*")
                if p.name.lower() in ("fuegod", "fuegod.exe", "walletd",
                                      "walletd.exe")
                and p.is_file()}

    before = daemon_files()
    proc = stack.open()
    problems = []
    reply = wait_until(stack.health, HEALTH_DEADLINE)
    if not reply:
        problems.append("walletd did not answer /health within %d s"
                        % HEALTH_DEADLINE)
    time.sleep(15)
    reply = stack.health() or reply
    if stack.trap.hits:
        problems.append("network request attempted: %s" % stack.trap.hits[0])
    added = daemon_files() - before
    if added:
        problems.append("binaries appeared: %s" % sorted(added))
    if stack.tracker.nodes():
        problems.append("a node process is running")
    if reply:
        node = reply.get("node") or {}
        if "missing" not in str(node.get("last_error") or ""):
            problems.append("health does not name the fault, last_error is %r"
                            % node.get("last_error"))
        if reply.get("phase") != "degraded":
            problems.append("phase is %r, not degraded" % reply.get("phase"))
    require(proc.poll() is None, "walletd exited with code %s" % proc.poll())
    require(not problems, "; ".join(problems))
    stack.close(proc)


SCENARIOS = {
    "S1": (s1_open_close, "open and close cycles"),
    "S2": (s2_node_killed, "node force-killed"),
    "S3": (s3_walletd_killed, "walletd force-killed, then reopened"),
    "S4": (s4_ports_taken, "node ports taken by another program"),
    "S5": (s5_parent_dies, "parent dies without warning"),
    "S6": (s6_node_missing, "fuegod missing from the bundle"),
}


def main():
    if sys.argv[1:2] == ["--parent-helper"]:
        parent_helper(sys.argv[2])
        return 0
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--logs", type=Path, default=Path("smoke-logs"))
    parser.add_argument("--only", default=",".join(SCENARIOS))
    parser.add_argument("--cycles", type=int, default=20)
    args = parser.parse_args()
    bundle = args.bundle.resolve()
    for name in ("fuego_walletd", "fuegod"):
        if not (binary_dir(bundle) / (name + EXE)).is_file():
            parser.error("bundle has no %s in %s" % (name, binary_dir(bundle)))
    wanted = args.only.split(",")
    unknown = [n for n in wanted if n not in SCENARIOS]
    if unknown or args.cycles < 2:
        parser.error("unknown scenarios %s or fewer than 2 cycles" % unknown)

    logs = args.logs.resolve()
    logs.mkdir(parents=True, exist_ok=True)
    ports = PortPool()
    results = []
    for name in wanted:
        run, title = SCENARIOS[name]
        started = time.monotonic()
        stack = None
        try:
            stack = Stack(name, bundle, logs, ports, pin_p2p=name != "S4")
            run(stack, args)
            verdict = "PASS"
        except Exception as error:
            verdict = "FAIL: %s%s" % (
                "" if isinstance(error, Failure) else type(error).__name__ + " ",
                error)
        finally:
            if stack:
                stack.dispose()
        results.append("%s %s (%.0f s) %s" % (
            name, title, time.monotonic() - started, verdict))
        print(results[-1], flush=True)
    (logs / "summary.txt").write_text("\n".join(results) + "\n")
    return 1 if any(" FAIL: " in r for r in results) else 0


if __name__ == "__main__":
    sys.exit(main())
