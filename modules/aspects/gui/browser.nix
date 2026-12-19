{
  den,
  inputs,
  lib,
  ...
}:
let
  heliumExtensionIds = [
    "nngceckbapebfimnlniiiahkandclblb"
    "dbepggeogbaibhgnhhndojpepiihcmeb"
  ];

  # YouTube-only extensions (SponsorBlock, DeArrow, ImprovedTube). These
  # are installed only in the isolated helium-youtube profile through
  # External Extensions files (see xdg.configFile below), not by the
  # global policy in /etc/chromium/policies/managed/helium-nixos.json.
  heliumYouTubeExtensionIds = [
    "mnjggcdmjocbbbhaepdhchncahnbgone"
    "enamippconapkdmgfgjchkhakpfinmaj"
    "bnomihfieiccainjcjblhegjgglakjdd"
  ];

in
{
  flake-file.inputs.firefox-addons = {
    url = "github:petrkozorezov/firefox-addons-nix";
    inputs.flake-utils.follows = "flake-utils";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  flake-file.inputs.helium-nix = {
    url = "github:oxcl/nix-flake-helium-browser";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  den.aspects.gui.provides.browser = {
    nixos = {
      nixpkgs.overlays = [
        inputs.firefox-addons.overlays.default
        (final: prev: {
          firefox-addons = final.lib.mapAttrs (
            name: pkg:
            pkg.overrideAttrs (old: {
              meta = old.meta // {
                license = final.lib.licenses.unfree;
              };
            })
          ) prev.firefox-addons;
        })
      ];

      # We generate this file ourselves. Chromium needs a fresh mtime to
      # settle policy reloads, so copy it even after NixOS fixes its files.
      environment.etc."chromium/policies/managed/helium-nixos.json".mode = "0644";
      environment.etc."chromium/policies/managed/helium-nixos.json".text = builtins.toJSON {
        BrowserSignin = 0;
        PasswordManagerEnabled = false;
        ExtensionSettings = lib.genAttrs heliumExtensionIds (_: {
          installation_mode = "normal_installed";
          # Helium rewrites this Web Store URL to its extension proxy. The
          # Google URL bypasses that rewrite and stalls policy installs.
          update_url = "https://update-url-to-be-replaced.qjz9zk";
        });
      };
    };

    homeManager =
      {
        pkgs,
        config,
        osConfig,
        lib,
        ...
      }:
      let
        ndrop = pkgs.callPackage ../../_packages/ndrop.nix { };
        heliumPackage =
          (inputs.helium-nix.packages.${pkgs.stdenv.hostPlatform.system}.helium.override {
            flags = config.programs.helium.flags;
          }).overrideAttrs
            (old: {
              postInstall = (old.postInstall or "") + ''
                sed -i '/^MimeType=/d' "$out/share/applications/helium.desktop"
              '';
            });

        # Owns the dedicated YouTube Helium --app process over Chromium's
        # --remote-debugging-pipe (two socketpairs on inherited fds 3/4,
        # null-delimited JSON). The window is always created with
        # --app=https://www.youtube.com so its Wayland app-id stays
        # chrome-www.youtube.com__-Default (niri rule + ndrop matching);
        # watch URLs sent later by url-router navigate the same page
        # target in place via CDP Page.navigate. Follow-up invocations
        # reach the running launcher through a user-private unix socket
        # in XDG_RUNTIME_DIR.
        # E302/E303/E305: nixpkgs-fmt collapses blank lines inside this string.
        heliumYouTube =
          pkgs.writers.writePython3Bin "helium-youtube"
            {
              flakeIgnore = [
                "E501"
                "E302"
                "E303"
                "E305"
              ];
            }
            ''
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
              HELIUM = "${heliumPackage}/bin/helium"
              NDROP = "${ndrop}/bin/ndrop"
              TRUE = "${pkgs.coreutils}/bin/true"
              LOG_FILE = os.environ.get("HELIUM_YOUTUBE_LOG", os.devnull)

              def log(msg):
                  try:
                      with open(LOG_FILE, "a") as fh:
                          stamp = time.strftime("%H:%M:%S")
                          fh.write(f"{stamp} helium-youtube[{os.getpid()}]: {msg}\n")
                  except OSError:
                      pass

              def runtime_socket_path():
                  base = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
                  return os.path.join(base, "helium-youtube.sock")

              def profile_dir():
                  base = os.environ.get("XDG_CONFIG_HOME") or os.path.join(
                      os.path.expanduser("~"), ".config")
                  return os.path.join(base, "helium-youtube")

              def host_of(url):
                  try:
                      parts = urlsplit(url.strip())
                  except ValueError:
                      return None
                  if parts.scheme not in ("http", "https"):
                      return None
                  return (parts.hostname or "").lower() or None

              def is_youtube_url(url):
                  return host_of(url) in YT_HOSTS

              def move_high(sock):
                  new = fcntl.fcntl(sock.fileno(), fcntl.F_DUPFD, 10)
                  sock.close()
                  return socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, fileno=new)

              def try_connect(path, attempts=4):
                  for attempt in range(attempts):
                      conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                      conn.settimeout(0.4)
                      try:
                          conn.connect(path)
                          return conn
                      except FileNotFoundError:
                          conn.close()
                          return None
                      except OSError:
                          conn.close()
                          time.sleep(0.15)
                  return None

              def send_request(conn, url):
                  request = json.dumps({"url": url} if url else {})
                  try:
                      conn.sendall(request.encode() + b"\n")
                      conn.shutdown(socket.SHUT_WR)
                      conn.settimeout(25)
                      reply = b""
                      while b"\n" not in reply:
                          chunk = conn.recv(4096)
                          if not chunk:
                              break
                          reply += chunk
                  finally:
                      conn.close()
                  return json.loads(reply.decode())

              def ack(conn, ok, error=None):
                  try:
                      reply = {"ok": ok}
                      if error:
                          reply["error"] = error
                      conn.sendall(json.dumps(reply).encode() + b"\n")
                  except OSError:
                      pass
                  try:
                      conn.close()
                  except OSError:
                      pass

              class Launcher:
                  def __init__(self):
                      self.next_id = 1
                      self.helium = None
                      self.cmd_w = None
                      self.evt_r = None
                      self.server = None
                      self.bound_ino = None
                      self.page_targets = {}
                      self.session = None
                      self.session_target = None
                      self.attach_url = None
                      self.attach_target = None
                      self.attach_tries = 0
                      self.current_url = None
                      self.pending_url = None
                      self.pending_deadline = 0.0
                      self.pending_waiting = []
                      self.poll_at = 0.0
                      self.cdp_wait = {}
                      self.nav_url = None
                      self.nav_tries = 0
                      self.waiting = []
                      self.client_bufs = {}
                      self.children = []
                      self.stop = False
                      self.buf = b""

                  def send_cdp(self, msg):
                      try:
                          self.cmd_w.sendall(json.dumps(msg).encode() + b"\0")
                      except OSError as err:
                          log(f"cdp send failed: {err}")
                          self.stop = True

                  def cdp_id(self):
                      self.next_id += 1
                      return self.next_id

                  def spawn(self, url):
                      cmd_r, cmd_w = socket.socketpair()
                      evt_r, evt_w = socket.socketpair()
                      # Move every end above 10 first: otherwise one of the
                      # ends can itself land on fd 3/4 and be clobbered by
                      # the dup2 calls below.
                      cmd_r, cmd_w = move_high(cmd_r), move_high(cmd_w)
                      evt_r, evt_w = move_high(evt_r), move_high(evt_w)
                      self.cmd_w = cmd_w
                      self.evt_r = evt_r
                      evt_r.setblocking(False)
                      os.dup2(cmd_r.fileno(), 3, inheritable=True)
                      os.dup2(evt_w.fileno(), 4, inheritable=True)
                      logfh = open(LOG_FILE, "a")
                      try:
                          self.helium = subprocess.Popen(
                              [HELIUM, "--user-data-dir=" + profile_dir(),
                               "--app=" + url, "--remote-debugging-pipe"],
                              pass_fds=(3, 4), stdin=subprocess.DEVNULL,
                              stdout=logfh, stderr=logfh,
                              start_new_session=True)
                      finally:
                          logfh.close()
                      os.close(3)
                      os.close(4)
                      cmd_r.close()
                      evt_w.close()
                      self.current_url = url
                      log(f"launched helium pid {self.helium.pid} app={url}")

                  def bind_socket(self, url=None):
                      path = runtime_socket_path()
                      last = None
                      for _ in range(5):
                          srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                          try:
                              srv.bind(path)
                              srv.listen(4)
                              os.chmod(path, 0o600)
                              self.bound_ino = os.stat(path).st_ino
                              # Keep the listener above 3/4: spawn() dup2s the
                              # debug pipe onto fd 3/4 and would clobber it.
                              return move_high(srv)
                          except OSError as err:
                              last = err
                              srv.close()
                              peer = try_connect(path, attempts=1)
                              if peer is not None:
                                  try:
                                      send_request(peer, url)
                                  except (OSError, ValueError):
                                      pass
                                  log("another launcher took the socket; forwarded request")
                                  raise SystemExit(0)
                              try:
                                  os.unlink(path)
                              except OSError:
                                  pass
                              time.sleep(0.2)
                      log(f"cannot bind {path}: {last}")
                      raise SystemExit(1)

                  def run(self):
                      for sig in (signal.SIGTERM, signal.SIGINT):
                          signal.signal(sig, self.got_signal)
                      self.poll_at = 0.0
                      try:
                          while not self.stop:
                              watches = [self.evt_r, self.server]
                              watches.extend(self.client_bufs)
                              try:
                                  readable, _, _ = select.select(watches, [], [], 0.4)
                              except InterruptedError:
                                  continue
                              except OSError:
                                  self.client_bufs = {
                                      conn: buf
                                      for conn, buf in self.client_bufs.items()
                                      if conn.fileno() != -1
                                  }
                                  continue
                              for obj in readable:
                                  if obj is self.evt_r:
                                      self.read_chromium()
                                  elif obj is self.server:
                                      self.accept_client()
                                  else:
                                      self.read_client(obj)
                              now = time.monotonic()
                              self.reap_children()
                              if self.pending_url and now > self.pending_deadline:
                                  url = self.pending_url
                                  self.pending_url = None
                                  self.ack_pending_waiting(ok=False, error="timed out waiting for the YouTube window")
                                  self.ack_waiting(ok=False, error="timed out waiting for the YouTube window")
                                  log(f"gave up waiting for target: {url}")
                              elif (self.pending_url or not self.page_targets) and now >= self.poll_at:
                                  self.poll_at = now + 0.5
                                  self.poll_targets()
                      finally:
                          self.cleanup()

                  def got_signal(self, *_args):
                      self.stop = True

                  def reap_children(self):
                      alive = []
                      for proc in self.children:
                          if proc.poll() is None:
                              alive.append(proc)
                      self.children = alive

                  def accept_client(self):
                      try:
                          conn, _ = self.server.accept()
                      except OSError:
                          return
                      conn.setblocking(False)
                      self.client_bufs[conn] = b""

                  def read_client(self, conn):
                      try:
                          data = conn.recv(4096)
                      except (BlockingIOError, InterruptedError):
                          return
                      except OSError:
                          data = b""
                      buf = self.client_bufs.pop(conn, b"") + data
                      if data and b"\n" not in buf and len(buf) < 8192:
                          self.client_bufs[conn] = buf
                          return
                      line = buf.split(b"\n", 1)[0]
                      if line.strip():
                          self.handle_command(conn, line)
                      else:
                          ack(conn, ok=True)

                  def handle_command(self, conn, line):
                      try:
                          req = json.loads(line.decode())
                      except (ValueError, UnicodeDecodeError):
                          req = {}
                      url = req.get("url")
                      if url is None:
                          ack(conn, ok=True)
                          self.focus_window()
                      elif not is_youtube_url(url):
                          ack(conn, ok=False, error="not a youtube url")
                          log(f"refused non-youtube url: {url}")
                      elif self.attach_url is not None or self.nav_url is not None:
                          self.pending_url = url
                          self.pending_deadline = time.monotonic() + 15
                          self.pending_waiting.append(conn)
                      else:
                          self.waiting.append(conn)
                          self.start_navigation(url)

                  def start_navigation(self, url):
                      self.nav_tries = 0
                      self.attach_tries = 0
                      target = self.pick_target()
                      if target and self.session and self.session_target == target:
                          self.send_navigate(url)
                      elif target:
                          self.attach(target, url)
                      else:
                          self.pending_url = url
                          self.pending_deadline = time.monotonic() + 15
                          self.poll_targets()

                  def pick_target(self):
                      best = None
                      for tid, turl in self.page_targets.items():
                          if "youtube.com" in turl and (
                              best is None or "youtube.com" not in self.page_targets[best]
                          ):
                              best = tid
                      if best is None:
                          best = next(iter(self.page_targets), None)
                      return best

                  def poll_targets(self):
                      rid = self.cdp_id()
                      self.cdp_wait[rid] = "targets"
                      self.send_cdp({"id": rid, "method": "Target.getTargets"})

                  def attach(self, target_id, url):
                      rid = self.cdp_id()
                      self.cdp_wait[rid] = "attach"
                      self.attach_url = url
                      self.attach_target = target_id
                      log(f"attach {target_id} for {url}")
                      self.send_cdp({"id": rid,
                                     "method": "Target.attachToTarget",
                                     "params": {"targetId": target_id, "flatten": True}})

                  def send_navigate(self, url):
                      rid = self.cdp_id()
                      self.cdp_wait[rid] = "nav"
                      self.nav_url = url
                      log(f"navigate {url}")
                      self.send_cdp({"sessionId": self.session, "id": rid,
                                     "method": "Page.navigate", "params": {"url": url}})

                  def read_chromium(self):
                      try:
                          data = self.evt_r.recv(262144)
                      except (BlockingIOError, InterruptedError):
                          return
                      except OSError:
                          data = b""
                      if not data:
                          log("helium closed the debugging pipe")
                          self.stop = True
                          return
                      self.buf = getattr(self, "buf", b"") + data
                      while b"\0" in self.buf:
                          frame, self.buf = self.buf.split(b"\0", 1)
                          try:
                              msg = json.loads(frame)
                          except ValueError:
                              log(f"bad cdp frame: {frame[:120]}")
                              continue
                          self.handle_frame(msg)

                  def handle_frame(self, msg):
                      method = msg.get("method", "")
                      params = msg.get("params", {})
                      if method in ("Target.targetCreated", "Target.targetInfoChanged"):
                          info = params.get("targetInfo", {})
                          if info.get("type") == "page":
                              self.page_targets[info["targetId"]] = info.get("url", "")
                              self.maybe_resolve_pending()
                      elif method == "Target.targetDestroyed":
                          gone = params.get("targetId")
                          self.page_targets.pop(gone, None)
                          if gone is not None and gone == self.session_target:
                              self.session = None
                              self.session_target = None
                      elif "id" in msg:
                          kind = self.cdp_wait.pop(msg["id"], None)
                          if kind == "targets":
                              if "result" in msg:
                                  found = {}
                                  for info in msg["result"].get("targetInfos", []):
                                      if info.get("type") == "page":
                                          found[info["targetId"]] = info.get("url", "")
                                  self.page_targets = found
                                  if self.session_target not in found:
                                      self.session = None
                                      self.session_target = None
                                  self.maybe_resolve_pending()
                          elif kind == "attach":
                              url, self.attach_url = self.attach_url, None
                              target = self.attach_target
                              self.attach_target = None
                              if "result" in msg:
                                  self.attach_tries = 0
                                  self.session = msg["result"].get("sessionId")
                                  self.session_target = target
                                  if url:
                                      self.send_navigate(url)
                              else:
                                  log(f"attach failed: {msg.get('error')}")
                                  self.session = None
                                  self.session_target = None
                                  if url and self.attach_tries < 3:
                                      self.attach_tries += 1
                                      self.pending_url = url
                                      self.pending_deadline = time.monotonic() + 10
                                      self.poll_at = time.monotonic() + 0.5
                                  else:
                                      self.attach_tries = 0
                                      self.ack_waiting(ok=False, error="attach failed")
                          elif kind == "nav":
                              self.nav_done(msg)

                  def maybe_resolve_pending(self):
                      if not self.pending_url or self.attach_url is not None or self.nav_url is not None:
                          return
                      target = self.pick_target()
                      if not target:
                          return
                      url = self.pending_url
                      self.pending_url = None
                      if self.pending_waiting:
                          self.waiting.extend(self.pending_waiting)
                          self.pending_waiting = []
                      if target in self.page_targets and self.same_page(
                              self.page_targets[target], url):
                          log(f"already there: {url}")
                          self.focus_window()
                          self.ack_waiting(ok=True)
                      elif self.session and self.session_target == target:
                          self.send_navigate(url)
                      else:
                          self.attach(target, url)

                  @staticmethod
                  def same_page(have, want):
                      return (have or "").rstrip("/") == (want or "").rstrip("/")

                  def nav_done(self, msg):
                      url, self.nav_url = self.nav_url, None
                      failed = "error" in msg or bool(
                          msg.get("result", {}).get("errorText"))
                      if failed and self.nav_tries < 3:
                          self.nav_tries += 1
                          self.session = None
                          self.session_target = None
                          if self.pending_url is None:
                              self.pending_url = url
                              self.pending_deadline = time.monotonic() + 10
                          # The initial --app load can abort an early
                          # Page.navigate; wait briefly before retrying.
                          self.poll_at = time.monotonic() + 0.5
                          log(f"navigate failed, retrying: {msg.get('error') or msg.get('result', {}).get('errorText')}")
                          return
                      self.nav_tries = 0
                      if failed:
                          log(f"navigate failed: {msg.get('error') or msg.get('result', {}).get('errorText')}")
                          self.ack_waiting(ok=False, error="navigate failed")
                      else:
                          log(f"navigated {url}")
                          self.current_url = url
                          self.focus_window()
                          self.ack_waiting(ok=True)
                      if self.pending_url:
                          self.maybe_resolve_pending()

                  def focus_window(self):
                      try:
                          proc = subprocess.Popen(
                              [NDROP, "-F", "-c", APP_ID, TRUE],
                              stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              start_new_session=True)
                          self.children.append(proc)
                      except OSError as err:
                          log(f"focus failed: {err}")

                  def ack_waiting(self, ok, error=None):
                      waiting, self.waiting = self.waiting, []
                      for conn in waiting:
                          ack(conn, ok, error)

                  def ack_pending_waiting(self, ok, error=None):
                      waiting, self.pending_waiting = self.pending_waiting, []
                      for conn in waiting:
                          ack(conn, ok, error)

                  def cleanup(self):
                      path = runtime_socket_path()
                      try:
                          if self.bound_ino is not None and os.stat(path).st_ino == self.bound_ino:
                              os.unlink(path)
                      except OSError:
                          pass
                      if self.helium is not None and self.helium.poll() is None:
                          self.helium.terminate()
                          try:
                              self.helium.wait(timeout=5)
                          except subprocess.TimeoutExpired:
                              self.helium.kill()
                      log("launcher exit")

              def main():
                  url = None
                  for arg in sys.argv[1:]:
                      if arg.startswith("--app="):
                          url = arg[len("--app="):]
                      elif not arg.startswith("-"):
                          url = arg
                  if url is not None and not is_youtube_url(url):
                      print(f"helium-youtube: refusing non-YouTube URL: {url}", file=sys.stderr)
                      raise SystemExit(2)
                  path = runtime_socket_path()
                  conn = try_connect(path)
                  if conn is not None:
                      try:
                          result = send_request(conn, url)
                      except (OSError, ValueError):
                          raise SystemExit(4)
                      if result.get("ok"):
                          return
                      print(f"helium-youtube: {result.get('error', 'request failed')}",
                            file=sys.stderr)
                      raise SystemExit(3)
                  if os.fork():
                      os._exit(0)
                  os.setsid()
                  if os.fork():
                      os._exit(0)
                  devnull = os.open(os.devnull, os.O_RDWR)
                  for fd in (0, 1, 2):
                      os.dup2(devnull, fd)
                  if devnull > 2:
                      os.close(devnull)
                  launcher = Launcher()
                  try:
                      launcher.server = launcher.bind_socket(url)
                  except SystemExit:
                      raise
                  except OSError as err:
                      log(f"bind failed: {err}")
                      raise SystemExit(1)
                  try:
                      launcher.spawn(HOME_URL)
                  except OSError as err:
                      log(f"failed to spawn helium: {err}")
                      launcher.cleanup()
                      raise SystemExit(1)
                  if url and url != HOME_URL:
                      launcher.pending_url = url
                      launcher.pending_deadline = time.monotonic() + 20
                  launcher.run()

              if __name__ == "__main__":
                  main()
            '';

        # Default handler for http/https links opened by other apps
        # (for example ZapFast via xdg-open). YouTube links open as a
        # frameless --app window in the isolated helium-youtube
        # profile; music.youtube.com is excluded and falls through to
        # Firefox with every other host.
        urlRouter = pkgs.writeShellScriptBin "url-router" ''
          for url in "$@"; do
            host=""
            if [[ $url =~ ^[A-Za-z][A-Za-z0-9+.-]*://([^/?#]+) ]]; then
              host="''${BASH_REMATCH[1]}"
            fi
            host="''${host##*@}"
            host="''${host%%:*}"
            host="''${host,,}"
            case "$host" in
              youtube.com | www.youtube.com | m.youtube.com | youtu.be)
                ${heliumYouTube}/bin/helium-youtube "$url"
                ;;
              *)
                nohup firefox "$url" >/dev/null 2>&1 &
                ;;
            esac
          done
        '';

        hasStylix = config.lib ? stylix;
        readerColors = if hasStylix then config.lib.stylix.colors.withHashtag else null;

        # Simple.css / reader variables mapped onto the base16 palette, per the
        # Stylix style guide: base00 background, base01 alternate background,
        # base02 selection/border, base05 text. The secondary and faint text
        # roles are mixed with base05 below to keep them readable even when
        # base03/base04 are close to the background.
        readerPalette = {
          "--bg" = "base00";
          "--accent-bg" = "base01";
          "--text" = "base05";
          "--border" = "base02";
          "--accent" = "base05";
          "--accent-hover" = "base0E";
          "--code" = "base05";
          "--preformatted" = "base05";
          "--code-bg" = "base01";
          "--code-border" = "base02";
          "--selection" = "base02";
          "--disabled" = "base01";
        };

        # Tridactyl reader theme derived from the Stylix base16 palette. Keeps
        # the Obsidian reader typography (system-ui, 16px, 1.6 line height,
        # 38em measure, heading scale) but takes every color from the scheme
        # configured in modules/aspects/style.nix.
        tridactylReaderCss =
          if readerColors == null then
            null
          else
            ''
              /*
               * Tridactyl reader theme derived from the Stylix palette.
               *
               * Tridactyl injects this file as a <style> element inside the
               * #reader-content iframe, after reader.css and content.css, so
               * these rules override Simple.css.
               */

              :root {
                  color-scheme: dark;

                  --sans-font: system-ui, -apple-system, sans-serif;
                  --mono-font: ui-monospace, "SFMono-Regular", Menlo, Consolas, monospace;
                  --standard-border-radius: 0.6rem;
                  --radius: 0.6rem;

              ${lib.concatStringsSep "\n" (
                lib.mapAttrsToList (name: base: "    ${name}: ${readerColors.${base}};") readerPalette
              )}

                  /* Keep reader metadata, captions, and list markers readable. */
                  --text-light: color-mix(in srgb, var(--text) 70%, ${readerColors.base04} 30%);
                  --text-muted: var(--text-light);
                  --text-faint: color-mix(in srgb, var(--text) 70%, ${readerColors.base03} 30%);

                  --marked: transparent;

                  --font-size: calc(16px + 0.25vw);
                  --line-height: 1.6;
                  --content-width: 38em;
                  --p-spacing: 1rem;
              }

              html {
                  font-family: var(--sans-font);
              }

              body#tridactyl-reader {
                  background-color: var(--bg);
                  color: var(--text);
                  font-family: var(--sans-font);
                  font-size: var(--font-size);
                  line-height: var(--line-height);
                  text-align: left;
                  hyphens: none;
                  margin: 0;
                  padding: 0;
                  -webkit-font-smoothing: antialiased;
              }

              ::selection {
                  background-color: var(--selection);
              }

              body#tridactyl-reader > header {
                  background-color: transparent;
                  border-bottom: 0;
                  text-align: left;
                  padding: max(4rem, 4vh) 0 0;
                  width: var(--content-width);
                  max-width: calc(100% - 2rem);
                  margin: 0 auto max(2rem, 3vh);
              }

              body#tridactyl-reader > header h1 {
                  font-size: 1.6em;
                  font-weight: 700;
                  letter-spacing: -0.02em;
                  line-height: 1.2;
                  margin: 0 0 0.5em;
                  max-width: none;
                  text-wrap: pretty;
              }

              body#tridactyl-reader > header p {
                  color: var(--text-muted);
                  font-size: 0.9em;
                  line-height: 1.5;
                  margin: 0 0 0.25em;
                  max-width: none;
              }

              body#tridactyl-reader > header p:first-of-type:not(:last-of-type) {
                  color: var(--text);
                  font-weight: 500;
              }

              body#tridactyl-reader > main {
                  width: var(--content-width);
                  max-width: calc(100% - 2rem);
                  margin: 0 auto;
                  padding: 0 0 4rem;
              }

              h1, h2, h3, h4, h5, h6 {
                  color: var(--text);
                  font-weight: 700;
                  text-wrap: pretty;
                  overflow-wrap: break-word;
              }

              h1 { font-size: 1.6em; letter-spacing: -0.02em; line-height: 1.2; margin: 0 0 0.5em; }
              h2 { font-size: 1.3em; letter-spacing: -0.015em; line-height: 1.2; margin: 1.8em 0 0.5em; }
              h3 { font-size: 1.225em; line-height: 1.3; margin: 2em 0 0.5em; }
              h4 { font-size: 1.15em; line-height: 1.4; margin: 2em 0 0; }
              h5 { font-size: 1em; line-height: 1.6; margin: 0 0 1em; }
              h6 { font-size: 1em; line-height: 1.6; text-transform: uppercase; letter-spacing: 0.05em; margin: 0 0 1em; }

              h1 + h2, h2 + h2, h2 + h3, h3 + h4 { margin-top: 0; }

              p { margin: 0 0 var(--p-spacing); }

              a, a:visited { color: var(--accent); text-decoration: underline; }
              a:hover { color: var(--accent-hover); text-decoration: underline; }
              sup a { color: var(--text-muted); text-decoration: none; }

              ol, ul {
                  padding: 0.5rem 0 1rem 0;
                  padding-inline-start: 1em;
                  margin: 0;
                  margin-inline-start: 0.5em;
              }

              ol > li, ul > li { padding: 0.15rem 0; }
              ol > li::marker, ul > li::marker { color: var(--text-faint); }
              ul > li { list-style: disc; }
              ul > li::marker { font-size: 95%; }
              ol > li p, ul > li p { margin-top: 0; margin-bottom: 0; }

              blockquote {
                  margin: var(--p-spacing) 0;
                  padding-inline-start: 1.5rem;
                  border-left: 2px solid var(--text-faint);
                  color: inherit;
                  font-style: normal;
              }

              hr {
                  background-color: var(--border);
                  width: 100%;
                  border: 0;
                  height: 1px;
                  margin: 1.5em 0;
              }

              code, pre, kbd, samp, tt {
                  font-family: var(--mono-font);
                  font-size: 0.8em;
                  color: var(--text);
                  background-color: var(--code-bg);
                  border: 1px solid var(--code-border);
                  border-radius: 4px;
              }

              code, kbd, samp, tt { padding: 0.1em 0.25em; }

              pre {
                  white-space: pre;
                  max-width: 100%;
                  overflow-x: auto;
                  padding: 0.75rem 1rem;
                  margin: var(--p-spacing) 0;
              }

              pre code, pre pre, pre kbd, pre samp, pre tt {
                  font-size: inherit;
                  border: 0;
                  background-color: transparent;
                  padding: 0;
              }

              table {
                  font-size: 0.9em;
                  line-height: calc(var(--line-height) * 0.9);
                  border-collapse: collapse;
                  max-width: 100%;
                  width: auto;
                  margin: 1.5rem 0;
              }

              table tr td, table tr th {
                  padding: 0.25em 0.5em;
                  border: 1px solid var(--border);
                  text-align: left;
              }

              table th { font-weight: 700; background-color: transparent; }
              table tr:nth-child(even) { background-color: transparent; }

              table caption {
                  font-weight: 700;
                  margin-bottom: 0.5rem;
                  color: var(--text);
                  text-align: left;
              }

              img, video { max-width: 100%; height: auto; border-radius: var(--radius); }
              figure { margin: 1em 0; overflow-x: auto; }

              figcaption, caption {
                  color: var(--text-muted);
                  font-size: 85%;
                  line-height: calc(var(--line-height) * 0.9);
                  margin-top: 0.5em;
                  margin-bottom: 1em;
                  text-align: left;
              }

              small[class*="caption"] { color: var(--text-muted); font-size: 85%; }

              mark {
                  color: var(--text);
                  background-color: transparent;
                  padding: 0;
                  border-radius: 0;
              }

              article, section, fieldset { border: 0; border-radius: 0; padding: 0; margin: 0; }

              aside {
                  float: none;
                  width: auto;
                  margin: var(--p-spacing) 0;
                  padding: 0;
                  background-color: transparent;
                  border: 0;
                  border-radius: 0;
                  font-size: inherit;
              }

              details, summary { background-color: transparent; border: 0; padding: 0; margin: 0; }
              summary { font-weight: 700; cursor: pointer; }
            '';
      in
      {
        imports = [ inputs.helium-nix.homeModules.default ];

        # Keep bookmarks, preferences and sessions without cookies or tracking databases.
        home.backup.paths = [
          ".config/net.imput.helium/Default/Bookmarks"
          ".config/net.imput.helium/Default/Preferences"
          ".config/net.imput.helium/Default/Sessions"
          ".config/net.imput.helium/Local State"
        ];

        home.packages = [
          (pkgs.writeShellScriptBin "helium-ecoportal" ''
            exec ${heliumPackage}/bin/helium \
              --user-data-dir="''${XDG_CONFIG_HOME:-$HOME/.config}/helium-ecoportal" \
              --class=helium-ecoportal \
              "$@"
          '')
          heliumYouTube
          urlRouter
        ];

        xdg.desktopEntries.helium-ecoportal = {
          name = "Helium (ecoPortal)";
          genericName = "Web Browser";
          comment = "Isolated Helium profile for ecoPortal work";
          exec = "helium-ecoportal %U";
          icon = "${heliumPackage}/share/icons/hicolor/256x256/apps/helium.png";
          terminal = false;
          categories = [
            "Network"
            "WebBrowser"
          ];
          settings.StartupWMClass = "helium-ecoportal";
        };

        xdg.desktopEntries.helium-youtube = {
          name = "Helium (YouTube)";
          genericName = "Web Browser";
          comment = "Isolated Helium profile for YouTube";
          exec = "helium-youtube %U";
          icon = "${heliumPackage}/share/icons/hicolor/256x256/apps/helium.png";
          terminal = false;
          categories = [
            "Network"
            "WebBrowser"
          ];
          # The launcher always creates the window with --app=https://www.youtube.com,
          # so Chromium derives this app-id for it.
          settings.StartupWMClass = "chrome-www.youtube.com__-Default";
        };

        xdg.desktopEntries.url-router = {
          name = "URL Router";
          genericName = "Web Browser";
          comment = "Route YouTube links to isolated Helium, other links to Firefox";
          exec = "${urlRouter}/bin/url-router %U";
          icon = "${heliumPackage}/share/icons/hicolor/256x256/apps/helium.png";
          terminal = false;
          categories = [
            "Network"
            "WebBrowser"
          ];
          mimeType = [
            "x-scheme-handler/http"
            "x-scheme-handler/https"
          ];
          settings.NoDisplay = true;
        };

        xdg.mimeApps = {
          enable = true;
          defaultApplications = {
            "x-scheme-handler/http" = "url-router.desktop";
            "x-scheme-handler/https" = "url-router.desktop";
          };
        };

        # Chromium reads <user-data-dir>/External Extensions/<id>.json
        # for per-profile installs. The helium-youtube wrapper points
        # --user-data-dir at this directory, so these three extensions
        # install only there. The placeholder update URL mirrors the
        # global policy above.
        xdg.configFile =
          lib.genAttrs (map (id: "helium-youtube/External Extensions/${id}.json") heliumYouTubeExtensionIds)
            (_: {
              text = builtins.toJSON {
                external_update_url = "https://update-url-to-be-replaced.qjz9zk";
              };
            });

        home.file = {
          ".config/tridactyl/themes/stylix.css" = lib.mkIf hasStylix {
            text = tridactylReaderCss;
          };
          ".config/tridactyl/tridactylrc".text = ''
            " General Settings
            set configversion 2.0
            set newtab about:blank
            set markjumpnoisy false
            set modeindicatormodes.ignore false
            set theme midnight
            set editorcmd xdg-terminal-exec -- nvim
            set smoothscroll true
            set tabsort mru

            set searchurls.n https://mynixos.com/search?q=%s
            set searchurls., https://search.nixos.org/packages?channel=unstable&query=%s

            " Binds
            bind ;c hint -c [class*="expand"],[class*="togg"],[class="comment_folder"]

            alias xdgopen js -p tri.excmds.shellescape(JS_ARG).then(url => tri.excmds.exclaim_quiet('xdg-open ' + url))
            bind ;y hint -W xdgopen

            unbind <F1>
            unbind <C-e>

            bind gd tabdetach

            bind J tabnext --nowrap
            bind K tabprev --nowrap

            bind gr reader

            " Subconfig binds
            bindurl .*.youtube.com/watch yy composite urlmodify_js -Q list | urlmodify_js -Qu index | urlmodify_js -ru .*\.youtube\.com/watch\?v= https://youtu.be/ | clipboard yank
            bindurl www.youtube.com gm urlmodify -t www music

            unbindurl x.com j
            unbindurl x.com k

            " Subconfig Settings
            seturl youtube.com modeindicator false
            ${lib.optionalString (
              osConfig.modules.services.domain or null != null
            ) "seturl jellyfin.${osConfig.modules.services.domain} modeindicator false"}

            " Reader theme (must run after the seturl lines above: colourscheme's
            " seturl is shimmed to the active tab's content script, which is only
            " guaranteed to be loaded by the end of the rc).
            colourscheme --module=reader stylix
          '';
        };
        programs = {
          firefox = {
            enable = true;
            nativeMessagingHosts = [ pkgs.tridactyl-native ];

            policies = {
              CaptivePortal = false;
              DisableAppUpdate = true;
              DisableFirefoxStudies = true;
              DisablePocket = true;
              DisableProfileImport = true;
              DisableTelemetry = true;
              HardwareAcceleration = true;
              NoDefaultBookmarks = true;
              OverrideFirstRunPage = "";
              OverridePostUpdatePage = "";
              PasswordManagerEnabled = false;
              OfferToSaveLogins = false;
              OfferToSaveLoginsDefault = false;
              Preferences = {
                "browser.translations.automaticallyPopup" = false;
                "datareporting.policy.firstRunURL" = "";
                "extensions.autoDisableScopes" = 0;
                "network.trr.mode" = 5;
                "toolkit.legacyUserProfileCustomizations.stylesheets" = true;
                "sidebar.verticalTabs" = true;
                "sidebar.visibility" = "expand-on-hover";
                "sidebar.animation.expand-on-hover.delay-duration-ms" = 0;
                "sidebar.animation.expand-on-hover.duration-ms" = 0;
              };
            };

            profiles =
              let
                commonProfile = {
                  userChrome = ''
                    #sidebar-button { display: none !important; }
                  '';
                  extensions = with pkgs.firefox-addons; {
                    force = true;
                    settings = {
                      "${ublock-origin.addonId}".settings = {
                        "selectedFilterLists" = [
                          "user-filters"
                          "ublock-filters"
                          "ublock-badware"
                          "ublock-privacy"
                          "ublock-quick-fixes"
                          "ublock-unbreak"
                          "easylist"
                          "easyprivacy"
                          "urlhaus-1"
                          "plowe-0"
                          "adguard-other-annoyances"
                          "adguard-popup-overlays"
                          "adguard-widgets"
                        ];
                        "whitelist" = [
                          "chrome-extension-scheme"
                          "meet.google.com"
                          "moz-extension-scheme"
                        ];
                      };
                    };
                    packages = [
                      tridactyl-vim
                      ublock-origin
                    ];
                  };
                };
              in
              {
                default = commonProfile // {
                  id = 0;
                  path = "default";
                  extensions = with pkgs.firefox-addons; {
                    force = true;
                    settings = {
                      "addon@darkreader.org".settings = {
                        schemeVersion = 0;
                        enabled = true;
                        fetchNews = true;
                        theme = {
                          mode = 1;
                          brightness = 100;
                          contrast = 100;
                          grayscale = 0;
                          sepia = 0;
                          useFont = false;
                          textStroke = 0;
                          engine = "dynamicTheme";
                          darkSchemeBackgroundColor = "#181a1b";
                          darkSchemeTextColor = "#e8e6e3";
                          lightSchemeBackgroundColor = "#dcdad7";
                          lightSchemeTextColor = "#181a1b";
                          scrollbarColor = "";
                          selectionColor = "auto";
                          styleSystemControls = false;
                          lightColorScheme = "Default";
                          darkColorScheme = "Default";
                          immediateModify = false;
                        };
                        presets = [ ];
                        customThemes = [ ];
                        enabledByDefault = true;
                        enabledFor = [ ];
                        disabledFor = [ ];
                        changeBrowserTheme = false;
                        syncSettings = true;
                        syncSitesFixes = true;
                        automation.enabled = false;
                        previewNewDesign = true;
                        previewNewestDesign = false;
                        enableForPDF = true;
                        enableForProtectedPages = false;
                        enableContextMenus = false;
                        detectDarkTheme = true;
                        notifyOfNews = false;
                      };
                    };
                    packages = [
                      darkreader
                      bitwarden-password-manager
                      refined-github-
                      raindropio
                      # ActivityWatch web extension: enrolled only in this
                      # personal Firefox profile, never by global policy
                      # (Helium gets no enrollment). Its bucket id is the
                      # same for every Firefox profile on this host, so
                      # never enable it in a work profile: bucket filtering
                      # cannot separate mixed profiles after the fact.
                      aw-watcher-web
                    ];
                  };
                  search = {
                    force = true;
                    engines = {
                      "Nix options" = {
                        urls = [ { template = "https://mynixos.com/search?q={searchTerms}"; } ];
                        definedAliases = [ "n" ];
                      };
                      "Nixpkgs" = {
                        urls = [ { template = "https://search.nixos.org/packages?channel=unstable&query={searchTerms}"; } ];
                        definedAliases = [
                          "np"
                          ","
                        ];
                      };
                      "IMDb" = {
                        urls = [ { template = "https://www.imdb.com/find?q={searchTerms}&s=all"; } ];
                        definedAliases = [ "imdb" ];
                      };
                      "youtube" = {
                        urls = [ { template = "https://www.youtube.com/results?search_query={searchTerms}"; } ];
                        definedAliases = [ "y" ];
                      };
                      "GitHub" = {
                        urls = [ { template = "https://github.com/search?q={searchTerms}"; } ];
                        definedAliases = [ "gh" ];
                      };
                    };
                    default = "google";
                  };
                };
              };
          };

          helium = {
            enable = true;
            package = heliumPackage;
            flags = [
              "--ozone-platform-hint=auto"
              "--force-renderer-accessibility"
            ];
          };
        };
      };
  };
}
