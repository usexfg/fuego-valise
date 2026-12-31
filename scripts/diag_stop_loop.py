import ctypes, os, random, shutil, subprocess, sys, tempfile, threading, time, urllib.request
from ctypes import wintypes

BIN = os.path.abspath(sys.argv[1])
ROUNDS = int(os.environ.get("ROUNDS", "1"))
HANG = 30
CDB = r"C:\Program Files (x86)\Windows Kits\10\Debuggers\x64\cdb.exe"
k32 = ctypes.WinDLL("kernel32", use_last_error=True)


def ctrl_break(pid):
    k32.FreeConsole()
    attached = k32.AttachConsole(pid)
    err = ctypes.get_last_error()
    sent = 0
    if attached:
        sent = k32.GenerateConsoleCtrlEvent(1, pid)
        err = ctypes.get_last_error()
        k32.FreeConsole()
    k32.AttachConsole(wintypes.DWORD(0xFFFFFFFF))
    return "attach=%d sent=%d err=%d" % (bool(attached), bool(sent), 0 if sent else err)


def http(port, path, data=None, timeout=3):
    try:
        with urllib.request.urlopen("http://127.0.0.1:%d%s" % (port, path), data=data, timeout=timeout) as r:
            return r.status
    except Exception as e:
        return type(e).__name__


def show(path, lines):
    try:
        text = open(path, errors="replace").read().splitlines()
    except OSError as e:
        print(e)
        return
    for line in text[-lines:]:
        print("    " + line[:200])


def cpu_seconds(proc):
    t = [ctypes.c_ulonglong() for _ in range(4)]
    k32.GetProcessTimes(wintypes.HANDLE(int(proc._handle)), *[ctypes.byref(x) for x in t])
    return (t[2].value + t[3].value) / 1e7


def cdb(proc, command):
    r = subprocess.run([CDB, "-pv", "-p", str(proc.pid), "-c", command + "; qd"],
                       capture_output=True, text=True, errors="replace", timeout=600)
    return r.stdout.splitlines()


dumped = 0


def evidence(proc, port, out, tag):
    global dumped
    before = cpu_seconds(proc)
    time.sleep(5)
    print("  cpu used in 5 s after the hang: %.1f s" % (cpu_seconds(proc) - before))
    dumped += 1
    if dumped > 2:
        return
    print("::group::HANG %s" % tag)
    print("  rpc now:", http(port, "/getinfo"))
    text = open(out, errors="replace").read()
    for mark in ("Core rpc server started", "Starting p2p net loop", "Stop signal sent", "Stopping NodeServer",
                 "NodeServer loop stopped", "p2p net loop stopped", "Stopping SwapDaemon", "tick thread stopped",
                 "Stopping swap offer relay", "Stopping core rpc server", "Deinitializing core",
                 "Deinitializing p2p", "Node stopped"):
        print("  mark %-28s %d" % (mark, text.count(mark)))
    show(out, 45)
    if os.path.exists(CDB):
        found = cdb(proc, '.foreach (a {s -[1]a 0 L?0x7fffffffffff "Accept failed: "}) {da ${a}}')
        hits = [l.split('"', 1)[1] for l in found if '"Accept failed: ' in l]
        for text in sorted(set(hits)):
            print('  memory: "%s  (x%d)' % (text, hits.count(text)))
        stack = cdb(proc, "~0kn 20")
        print("\n".join([l for l in stack if "ntdll!" in l or "fuegod" in l or "KERNEL" in l][-20:]))
    else:
        print("  no cdb")
    print("::endgroup::", flush=True)


def one(i, how, when, poll):
    data = tempfile.mkdtemp(prefix="stop%d-" % i)
    port, p2p = 29000 + 2 * i, 29001 + 2 * i
    out = os.path.join(data, "out.log")
    log = open(out, "w")
    proc = subprocess.Popen(
        [BIN, "--data-dir", data, "--testnet", "--no-console", "--log-level", "4",
         "--rpc-bind-ip", "127.0.0.1", "--rpc-bind-port", str(port),
         "--p2p-bind-ip", "127.0.0.1", "--p2p-bind-port", str(p2p), "--add-exclusive-node", "127.0.0.1:1"],
        stdin=subprocess.DEVNULL, stdout=log, stderr=log,
        creationflags=0x08000000 | 0x00000200)
    began = time.monotonic()
    if when == "load":
        time.sleep(random.uniform(0, 1.5))
    else:
        while proc.poll() is None and http(port, "/getinfo", timeout=1) != 200:
            if time.monotonic() - began > 90:
                break
            time.sleep(0.05)
        time.sleep(random.uniform(0, 1.0) if when == "soon" else 5)
    up = time.monotonic() - began
    stop = threading.Event()

    def poller():
        while not stop.is_set():
            http(port, "/getinfo", timeout=1)
            stop.wait(0.05)

    if poll:
        threading.Thread(target=poller, daemon=True).start()
        time.sleep(0.3)
    if proc.poll() is not None:
        stop.set()
        print("%3d %s/%s ended before the stop: %s" % (i, how, when, proc.returncode))
        show(out, 15)
        return "early"
    sig = ctrl_break(proc.pid) if how != "rpc" else "-"
    rpc = http(port, "/stop_daemon", data=b"") if how != "break" else "-"
    sent = time.monotonic()
    try:
        code = proc.wait(HANG)
        result = "clean" if code == 0 else "exit%#x" % (code & 0xFFFFFFFF)
    except subprocess.TimeoutExpired:
        result = "HANG"
    stop.set()
    tag = "%3d %s/%s poll=%d at=%.1fs %s rpc=%s -> %s in %.1fs" % (
        i, how, when, poll, up, sig, rpc, result, time.monotonic() - sent)
    print(tag, flush=True)
    if result == "HANG":
        try:
            evidence(proc, port, out, tag)
        finally:
            proc.kill()
            proc.wait()
    log.close()
    shutil.rmtree(data, ignore_errors=True)
    return result


random.seed(1)
cases = [(how, when, poll) for how in ("both", "break", "rpc") for when in ("load", "soon", "5s")
         for poll in (0, 1) if not (how == "rpc" and when == "load")] * ROUNDS
tally = {}
for i, (how, when, poll) in enumerate(cases):
    r = one(i, how, when, poll)
    t = tally.setdefault("%s/%s/poll%d" % (how, when, poll), {})
    t[r] = t.get(r, 0) + 1
print("TALLY")
for k, v in tally.items():
    print(" ", k, v)
hangs = sum(v.get("HANG", 0) for v in tally.values())
print("TOTAL stops=%d hangs=%d" % (len(cases), hangs))
sys.exit(1 if hangs else 0)
