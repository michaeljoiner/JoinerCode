#!/usr/bin/python3 -I
"""Checks that agents outlive joinerd, with the real binaries and a daemon of its own in a temp folder
(never the live one). Needs a debug build of joinerd and joiner.

  scripts/with-build-lock.sh scripts/test-restart.sh [--bin DIR] [--launchd]

--launchd also runs the test daemon as a launchd job of its own (label com.joinercode.restarttest.<pid>) and restarts
it the way the app does (kickstart -k, then bootout). The job is removed at the end."""
import json, os, plistlib, shutil, signal, socket, subprocess, sys, tempfile, time

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
argv = sys.argv[1:]
bin_dir = argv[argv.index("--bin") + 1] if "--bin" in argv else os.path.join(root, ".build/debug")
bin_dir = os.path.realpath(bin_dir)
joinerd, joiner = os.path.join(bin_dir, "joinerd"), os.path.join(bin_dir, "joiner")
T = tempfile.mkdtemp(prefix="jrst.", dir="/tmp")
T = os.path.realpath(T)
SOCK = T + "/s.sock"
ENV = {"PATH": "/usr/bin:/bin", "HOME": T, "CFFIXED_USER_HOME": T, "SHELL": "/bin/sh", "LANG": "en_US.UTF-8", "TMPDIR": T}
failures = []
started = []   # Popen objects of our daemons

def check(name, ok, detail=""):
    print(("ok    " if ok else "FAIL  ") + name + ("" if ok else "  " + str(detail)), flush=True)
    if not ok: failures.append(name)

def wait(f, seconds=8.0):
    end = time.time() + seconds
    while True:
        v = f()
        if v or time.time() > end: return v
        time.sleep(0.05)

def listening():
    s = socket.socket(socket.AF_UNIX)
    try: s.connect(SOCK); return True
    except OSError: return False
    finally: s.close()

def start(**env):
    p = subprocess.Popen([joinerd, "--foreground", "--socket", SOCK], env={**ENV, **env},
                         stdout=open(T + "/out.log", "a"), stderr=subprocess.STDOUT, start_new_session=True)
    started.append(p)
    if not wait(listening, 20): sys.exit("the test daemon did not start:\n" + open(T + "/out.log").read()[-2000:])
    return p

def alive(pid):
    try: os.kill(pid, 0)
    except OSError: return False
    st = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(st) and not st.startswith("Z")

def mine(marker):
    """Processes whose command line names our temp folder."""
    out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    return [int(l.split()[0]) for l in out.splitlines() if marker in l and T in l]

def cli(*a, **kw):
    return subprocess.run([joiner, *a], env={**ENV, "JOINER_SOCKET": SOCK}, capture_output=True, text=True, timeout=40, **kw)

class Control:
    def __init__(self):
        self.s = socket.socket(socket.AF_UNIX); self.s.connect(SOCK); self.s.settimeout(8); self.buf = b""; self.n = 0
        self.state = None
    def lines(self):
        while True:
            while b"\n" in self.buf:
                l, self.buf = self.buf.split(b"\n", 1)
                yield l
            d = self.s.recv(65536)
            if not d: return
            self.buf += d

def sessions():
    """id -> (state, title line) from `joiner ls`."""
    out = cli("ls").stdout.splitlines()[1:]
    return {l.split()[0]: l.split()[3] for l in out if l.strip() and l.strip() != "No sessions."}

def saved(sid):
    st = json.load(open(T + "/state.json"))
    return next(s for s in st["sessions"] if s["id"] == sid)

def attach(sid, send=b"", until=b"", seconds=6):
    s = socket.socket(socket.AF_UNIX); s.connect(SOCK)
    s.sendall(json.dumps({"attach": sid, "cols": 100, "rows": 30}).encode() + b"\n")
    got = b""; end = time.time() + seconds
    if send: time.sleep(0.2); s.sendall(send)
    s.settimeout(0.2)
    while time.time() < end and not (until and until in got):
        try: d = s.recv(65536)
        except (TimeoutError, socket.timeout): continue
        if not d: break
        got += d
    s.close()
    return got

def new_session(project):
    r = cli("new", "--project", project, "--harness", "generic", "--terminal")
    if r.returncode: sys.exit("joiner new failed: " + r.stderr)
    sid = r.stdout.strip()
    wait(lambda: os.path.exists(T + "/state.json") and any(s["id"] == sid and s.get("pid") for s in json.load(open(T + "/state.json"))["sessions"]))
    return sid, saved(sid)["pid"]

def stop_all():
    for p in started:
        if p.poll() is None:
            p.send_signal(signal.SIGINT)
            try: p.wait(8)
            except subprocess.TimeoutExpired: p.kill(); p.wait()
    for pid in mine("__keeper") + mine("joinerd"):
        os.kill(pid, signal.SIGKILL)

try:
    os.makedirs(T + "/proj")
    # A state file with one project, so sessions can be made from the CLI.
    d = start()
    d.send_signal(signal.SIGTERM); d.wait(10)
    check("a daemon with no agents leaves no keeper", wait(lambda: not mine("__keeper")))
    d = start()
    c = Control()
    c.s.sendall(b'{"requestID":"a","command":{"addProject":{"path":"%s","create":false}}}\n' % (T + "/proj").encode())
    project = None
    for l in c.lines():
        e = json.loads(l)
        if "reply" in e:
            r = e["reply"]
            if not r.get("ok"): sys.exit("addProject: " + str(r))
            p = r.get("payloadJSON") or r.get("payload")
            project = json.loads(p)["id"]; break
    sid, pid = new_session(project)
    check("the agent runs", alive(pid), pid)
    out = attach(sid, b"X=kept; printf '\\033[?2004h'; echo one-$X\n", b"one-kept")
    check("input and output work", b"one-kept" in out, out[-300:])
    check("a keeper runs", len(mine("__keeper")) == 1, mine("__keeper"))
    keeper = mine("__keeper")[0]
    time.sleep(1.3)

    for how, name in ((signal.SIGTERM, "SIGTERM"), (signal.SIGKILL, "SIGKILL")):
        d.send_signal(how); d.wait(10)
        check(name + ": the agent still runs", alive(pid))
        if how == signal.SIGTERM: check("the restart is announced", os.path.exists(SOCK + ".gap"))
        # A hook fired while no daemon listens waits for the next one.
        hook = subprocess.Popen([joiner, "hook", "Notification", "--session", sid], stdin=subprocess.DEVNULL, env={**ENV, "JOINER_SOCKET": SOCK})
        time.sleep(0.4)
        check(name + ": a hook waits for the next daemon", hook.poll() is None)
        d = start()
        check(name + ": and is then let go", hook.wait(10) == 0)
        s = wait(lambda: sessions().get(sid) not in (None, "exited") and sessions())
        check(name + ": the session is still running", bool(s), sessions())
        check(name + ": same process", wait(lambda: saved(sid).get("pid") == pid), saved(sid))
        out = attach(sid, b"echo again-$X-$$\n", b"again-kept-%d" % pid)
        check(name + ": its shell kept its state", b"again-kept-%d" % pid in out, out[-300:])
        check(name + ": earlier output replays", b"one-kept" in out)
        check(name + ": input modes are restored", b"\x1b[?2004h" in out)
        check(name + ": same keeper", mine("__keeper") == [keeper], mine("__keeper"))
        check(name + ": the marker is gone", not os.path.exists(SOCK + ".gap"))
        time.sleep(1.2)

    attach(sid, b"exit 3\n", seconds=1)
    check("the exit is noticed", wait(lambda: sessions().get(sid) == "exited"), sessions())
    check("the keeper lets go of it", not os.path.exists(T + "/terminals/" + sid + ".json"))

    # A permission prompt that is open across a restart gets its card back.
    sid, pid = new_session(project)
    payload = json.dumps({"hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": {"command": "ls /private"},
                          "session_id": "x", "cwd": T}).encode()
    held = subprocess.Popen([joiner, "hook", "PermissionRequest", "--session", sid], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            env={**ENV, "JOINER_SOCKET": SOCK})
    held.stdin.write(payload); held.stdin.close()
    holding = lambda: open(T + "/joinerd.log").read().count("holding PermissionRequest for Bash")
    waiting = lambda n: holding() == n and sessions().get(sid) == "needsInput" and held.poll() is None
    check("a permission request raises a card", wait(lambda: waiting(1)), (holding(), sessions()))
    for n, how in enumerate((signal.SIGTERM, signal.SIGKILL), 2):
        d.send_signal(how); d.wait(10); d = start()
        check("the card is back after signal %d" % how, wait(lambda: waiting(n)), (holding(), sessions()))
    held.kill(); held.wait()

    # The keeper dies: a new one takes over at once, and nothing else changes.
    sid, pid = new_session(project)
    keeper = mine("__keeper")[0]
    os.kill(keeper, signal.SIGKILL)
    check("a killed keeper is replaced", wait(lambda: mine("__keeper") not in ([], [keeper])), mine("__keeper"))
    d.send_signal(signal.SIGTERM); d.wait(10)
    d = start()
    check("and the agent survives the next restart", alive(pid) and wait(lambda: saved(sid).get("pid") == pid))

    # Keeper and daemon both gone: the terminal hangs up, and the session is an ordinary cut-off.
    os.kill(mine("__keeper")[0], signal.SIGSTOP)
    k = mine("__keeper")[0]
    d.kill(); d.wait(); os.kill(k, signal.SIGKILL)
    check("without a keeper the agent ends", wait(lambda: not alive(pid)))
    d = start()
    check("and its session is cut off as before", wait(lambda: sessions().get(sid) == "exited"), sessions())

    # A pid that belongs to another process now: the saved start time no longer matches.
    sid, pid = new_session(project)
    time.sleep(0.8)
    d.kill(); d.wait()
    st = json.load(open(T + "/state.json"))
    other = subprocess.Popen(["/bin/sleep", "60"])
    for s in st["sessions"]:
        if s["id"] == sid: s["pid"] = other.pid
    json.dump(st, open(T + "/state.json", "w"))
    d = start()
    check("a session with another pid is not taken over", sessions().get(sid) == "exited", sessions())
    check("the unclaimed agent is ended", wait(lambda: not alive(pid)))
    check("the other process is left alone", other.poll() is None)
    other.kill(); other.wait()

    # The owner's stop ends everything.
    sid, pid = new_session(project)
    r = cli("stop-all")
    check("stop-all stops the daemon", r.returncode == 0 and d.wait(10) == 0, r.stderr)
    check("and the agent", wait(lambda: not alive(pid)))
    check("and the keeper", wait(lambda: not mine("__keeper")))
    t = time.time(); cli("hook", "Stop", "--session", sid, stdin=subprocess.DEVNULL)
    check("hooks don't wait for a stopped daemon", time.time() - t < 1.5, time.time() - t)

    # Nobody comes back: the keeper ends the agents after its limit.
    d = start(JOINER_KEEPER_ORPHAN_LIMIT="2")
    sid, pid = new_session(project)
    d.kill(); d.wait()
    check("an agent nobody comes back for is ended", alive(pid) and wait(lambda: not alive(pid)))
    check("and its keeper leaves", wait(lambda: not mine("__keeper")))

    if "--launchd" in argv:
        label = "com.joinercode.restarttest.%d" % os.getpid()
        domain = "gui/%d" % os.getuid()
        plist = T + "/job.plist"
        plistlib.dump({"Label": label, "ProgramArguments": [joinerd, "--socket", SOCK], "RunAtLoad": True, "KeepAlive": {"SuccessfulExit": False},
                       "ThrottleInterval": 5, "EnvironmentVariables": ENV, "StandardErrorPath": T + "/job.err", "StandardOutPath": T + "/job.out"}, open(plist, "wb"))
        lc = lambda *a: subprocess.run(["launchctl", *a], capture_output=True, text=True)
        try:
            r = lc("bootstrap", domain, plist)
            check("launchd: the test job starts", wait(listening, 20), r.stderr)
            sid, pid = new_session(project)
            time.sleep(1)
            lc("kickstart", "-k", domain + "/" + label)
            wait(listening, 20)
            check("launchd: agent survives kickstart -k", alive(pid) and bool(wait(lambda: sessions().get(sid) not in (None, "exited"))), sessions())
            lc("bootout", domain + "/" + label); wait(lambda: not listening(), 10); time.sleep(1)
            check("launchd: agent survives bootout", alive(pid))
            d = start()
            check("launchd: and is taken back", wait(lambda: saved(sid).get("pid") == pid) and sessions().get(sid) != "exited")
        finally:
            lc("bootout", domain + "/" + label)
finally:
    stop_all()
    if failures: print("log: " + T + "/joinerd.log")
    else: shutil.rmtree(T, ignore_errors=True)
print("%d failed" % len(failures) if failures else "all passed")
sys.exit(1 if failures else 0)
