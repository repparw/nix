import fcntl
import json
import os
import select
import signal
import socket
import subprocess
import sys
import time
from urllib.parse import urlsplit

HOME_URL = "https://www.youtube.com"
YT_HOSTS = {"youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"}
APP_ID = "chrome-www.youtube.com__-Default"
HELIUM, NDROP, TRUE = "@helium@", "@ndrop@", "@true@"
LOG_FILE = os.environ.get("HELIUM_YOUTUBE_LOG", os.devnull)
SOCK_PATH = os.path.join(
    os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}",
    "helium-youtube.sock",
)
PROFILE_DIR = os.path.join(
    os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"),
    "helium-youtube",
)


def log(msg):
    try:
        with open(LOG_FILE, "a") as fh:
            fh.write(
                f"{time.strftime('%H:%M:%S')} helium-youtube[{os.getpid()}]: {msg}\n"
            )
    except OSError:
        pass


def is_youtube_url(url):
    try:
        parts = urlsplit(url.strip())
    except ValueError:
        return False
    return (
        parts.scheme in ("http", "https") and (parts.hostname or "").lower() in YT_HOSTS
    )


def move_high(sock):
    fd = fcntl.fcntl(sock.fileno(), fcntl.F_DUPFD, 10)
    sock.close()
    return socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, fileno=fd)


def connect_daemon(attempts=4):
    for _ in range(attempts):
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(0.4)
        try:
            conn.connect(SOCK_PATH)
            return conn
        except FileNotFoundError:
            conn.close()
            return None
        except OSError:
            conn.close()
            time.sleep(0.15)
    return None


def send_request(conn, url):
    with conn:
        conn.sendall(json.dumps({"url": url} if url else {}).encode() + b"\n")
        conn.shutdown(socket.SHUT_WR)
        conn.settimeout(25)
        return json.loads(conn.makefile("r").readline())


def focus_window():
    try:
        subprocess.run(
            [NDROP, "-F", "-c", APP_ID, TRUE],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
        )
    except (OSError, subprocess.TimeoutExpired) as err:
        log(f"focus failed: {err}")


class CDP:
    def __init__(self, cmd_w, evt_r):
        self.cmd_w, self.evt_r = cmd_w, evt_r
        self.buf = b""
        self.next_id = 0
        self.session = self.session_target = None

    def drain(self):
        try:
            data = self.evt_r.recv(262144)
        except (BlockingIOError, InterruptedError):
            return
        if not data:
            raise EOFError("helium closed the debugging pipe")
        self.buf += data
        if b"\0" in self.buf:
            self.buf = self.buf.rsplit(b"\0", 1)[1]

    def call(self, method, params=None, session_id=None, timeout=5.0):
        self.next_id += 1
        rid = self.next_id
        msg = {"id": rid, "method": method}
        if params:
            msg["params"] = params
        if session_id:
            msg["sessionId"] = session_id
        self.cmd_w.sendall(json.dumps(msg).encode() + b"\0")

        deadline = time.monotonic() + timeout
        while True:
            while b"\0" in self.buf:
                frame, self.buf = self.buf.split(b"\0", 1)
                try:
                    parsed = json.loads(frame)
                except ValueError:
                    continue
                if parsed.get("id") == rid:
                    return parsed
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.evt_r], [], [], remaining)[0]:
                raise TimeoutError(f"CDP timeout waiting for {method}")
            data = self.evt_r.recv(262144)
            if not data:
                raise EOFError("helium closed the debugging pipe")
            self.buf += data

    def navigate(self, url, timeout=15.0):
        deadline = time.monotonic() + timeout
        last_err = "timed out waiting for the YouTube window"
        while time.monotonic() < deadline:
            resp = self.call(
                "Target.getTargets",
                timeout=min(5.0, max(0.5, deadline - time.monotonic())),
            )
            pages = [
                t
                for t in resp.get("result", {}).get("targetInfos", [])
                if t.get("type") == "page"
            ]
            target = next(
                (t for t in pages if "youtube.com" in t.get("url", "")),
                pages[0] if pages else None,
            )
            if target is None:
                self._wait(0.25)
                continue

            tid = target["targetId"]
            if target.get("url", "").rstrip("/") == url.rstrip("/"):
                focus_window()
                return True, None

            if not self.session or self.session_target != tid:
                att = self.call(
                    "Target.attachToTarget", {"targetId": tid, "flatten": True}
                )
                if "result" not in att:
                    last_err = str(att.get("error", "attach failed"))
                    self._wait(0.4)
                    continue
                self.session, self.session_target = att["result"]["sessionId"], tid

            nav = self.call("Page.navigate", {"url": url}, session_id=self.session)
            err = nav.get("error") or nav.get("result", {}).get("errorText")
            if not err:
                log(f"navigated {url}")
                focus_window()
                return True, None

            # The initial --app load can abort an early Page.navigate with net::ERR_ABORTED.
            log(f"navigate failed, retrying: {err}")
            last_err = str(err)
            self.session = self.session_target = None
            self._wait(0.4)
        return False, last_err

    def _wait(self, seconds):
        if select.select([self.evt_r], [], [], seconds)[0]:
            self.drain()


def bind_socket(url):
    for _ in range(5):
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        old_umask = os.umask(0o077)
        try:
            srv.bind(SOCK_PATH)
            os.chmod(SOCK_PATH, 0o600)
            srv.listen(4)
            # Keep the listener above fds 3/4 so spawn_helium's dup2 cannot clobber it.
            return move_high(srv), os.stat(SOCK_PATH).st_ino
        except OSError:
            srv.close()
            if (peer := connect_daemon(attempts=1)) is not None:
                try:
                    send_request(peer, url)
                except (OSError, ValueError):
                    pass
                raise SystemExit(0)
            try:
                os.unlink(SOCK_PATH)
            except OSError:
                pass
            time.sleep(0.2)
        finally:
            os.umask(old_umask)
    raise SystemExit(1)


def spawn_helium():
    cmd_r, cmd_w = (move_high(s) for s in socket.socketpair())
    evt_r, evt_w = (move_high(s) for s in socket.socketpair())
    evt_r.setblocking(False)
    os.dup2(cmd_r.fileno(), 3, inheritable=True)
    os.dup2(evt_w.fileno(), 4, inheritable=True)
    with open(LOG_FILE, "a") as logfh:
        proc = subprocess.Popen(
            [
                HELIUM,
                f"--user-data-dir={PROFILE_DIR}",
                f"--app={HOME_URL}",
                "--remote-debugging-pipe",
            ],
            pass_fds=(3, 4),
            stdin=subprocess.DEVNULL,
            stdout=logfh,
            stderr=logfh,
            start_new_session=True,
        )
    os.close(3)
    os.close(4)
    cmd_r.close()
    evt_w.close()
    log(f"launched helium pid {proc.pid}")
    return proc, CDP(cmd_w, evt_r)


def run_daemon(initial_url):
    server, bound_ino = bind_socket(initial_url)
    helium, stop = None, False

    def on_signal(*_args):
        nonlocal stop
        stop = True

    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, on_signal)

    try:
        helium, cdp = spawn_helium()
        if initial_url and initial_url != HOME_URL:
            cdp.navigate(initial_url, timeout=20.0)

        while not stop:
            try:
                readable, _, _ = select.select([cdp.evt_r, server], [], [], 1.0)
            except InterruptedError:
                continue
            if cdp.evt_r in readable:
                cdp.drain()
            if server not in readable:
                continue
            conn, _ = server.accept()
            with conn:
                conn.settimeout(2.0)
                try:
                    req = json.loads(conn.makefile("r").readline() or "{}")
                except (OSError, ValueError):
                    req = {}
                url = req.get("url")
                if url is None:
                    conn.sendall(b'{"ok": true}\n')
                    focus_window()
                elif not is_youtube_url(url):
                    conn.sendall(b'{"ok": false, "error": "not a youtube url"}\n')
                else:
                    try:
                        ok, err = cdp.navigate(url, timeout=15.0)
                    except TimeoutError as exc:
                        ok, err = False, str(exc)
                    except (EOFError, OSError):
                        conn.sendall(b'{"ok": false, "error": "helium exited"}\n')
                        break
                    reply = {"ok": ok, **({"error": err} if err else {})}
                    conn.sendall(json.dumps(reply).encode() + b"\n")
    except (EOFError, OSError) as err:
        log(f"daemon loop ended: {err}")
    finally:
        try:
            if os.stat(SOCK_PATH).st_ino == bound_ino:
                os.unlink(SOCK_PATH)
        except OSError:
            pass
        if helium is not None and helium.poll() is None:
            helium.terminate()
            try:
                helium.wait(timeout=5)
            except subprocess.TimeoutExpired:
                helium.kill()
        log("launcher exit")


def main():
    args = sys.argv[1:]
    if args == ["--setup"]:
        os.execv(
            HELIUM, [HELIUM, f"--user-data-dir={PROFILE_DIR}", "chrome://extensions"]
        )
    if args and args[0] == "--daemon":
        run_daemon(args[1] if len(args) > 1 else None)
        return

    url = next(
        (
            a.removeprefix("--app=") if a.startswith("--app=") else a
            for a in args
            if a.startswith("--app=") or not a.startswith("-")
        ),
        None,
    )
    if url is not None and not is_youtube_url(url):
        print(f"helium-youtube: refusing non-YouTube URL: {url}", file=sys.stderr)
        raise SystemExit(2)

    if (conn := connect_daemon()) is not None:
        try:
            result = send_request(conn, url)
        except (OSError, ValueError):
            raise SystemExit(4)
        if not result.get("ok"):
            print(
                f"helium-youtube: {result.get('error', 'request failed')}",
                file=sys.stderr,
            )
            raise SystemExit(3)
        return

    subprocess.Popen(
        [sys.executable, sys.argv[0], "--daemon", *([url] if url else [])],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )


if __name__ == "__main__":
    main()
