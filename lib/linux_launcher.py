#!/usr/bin/env python3
"""Linux CDP overlay launcher for Antigravity.

Part of antigravity-zh-launcher. Mounts the locale overlay into Antigravity's
renderer via the loopback DevTools protocol without touching app.asar.

Usage: linux_launcher.py <app_dir> <overlay.js> <pid_file> [port ...]
`<app_dir>` is the directory containing the `antigravity-app` executable.
Only the Python standard library is used.
"""
import base64
import hashlib
import json
import os
import re
import signal
import socket
import struct
import subprocess
import sys
import time
import urllib.parse
import urllib.request

PREFERRED_PORTS = [58321, 58322, 58323, 58324, 58325]
IGNORED_TYPES = {"worker", "service_worker", "shared_worker", "background_page"}
SWARM_HOST_RE = re.compile(r"^swarm--swarm_board-[a-z0-9]{5}$")

no_proxy_opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
stopping = False


def _sig(_s, _f):
    global stopping
    stopping = True


def cdp_json(path, port, timeout=1.5):
    url = f"http://127.0.0.1:{port}{path}"
    with no_proxy_opener.open(urllib.request.Request(url, method="GET"), timeout=timeout) as r:
        if r.status != 200:
            raise RuntimeError(f"HTTP {r.status}")
        return json.loads(r.read(4 * 1024 * 1024).decode("utf-8"))


def is_target_page(raw_url):
    lower = (raw_url or "").lower()
    if lower.startswith("data:text/html"):
        return True
    try:
        u = urllib.parse.urlparse(raw_url)
    except Exception:
        return False
    host = (u.hostname or "").lower()
    return u.scheme in ("http", "https") and not u.username and host in ("127.0.0.1", "localhost", "::1")


def is_swarm_target(target):
    if target.get("type") != "iframe":
        return False
    try:
        u = urllib.parse.urlparse(target.get("url") or "")
    except Exception:
        return False
    if u.scheme != "plugin" or u.username or u.port is not None or u.path not in ("", "/") or u.query or u.fragment:
        return False
    return bool(SWARM_HOST_RE.match((u.hostname or "").lower()))


def validate_ws_url(raw_url, expected_port):
    u = urllib.parse.urlparse(raw_url or "")
    if u.scheme != "ws":
        raise ValueError("invalid scheme")
    host = (u.hostname or "").lower()
    if host not in ("127.0.0.1", "localhost"):
        raise ValueError("non-loopback host")
    if u.port != expected_port:
        raise ValueError("port mismatch")
    if not u.path.startswith("/devtools/page/"):
        raise ValueError("invalid devtools path")
    return u.path


def list_procs(main_exe):
    mains, allp = [], []
    real_exe = os.path.realpath(main_exe)
    candidates = {main_exe, real_exe}
    exe_name = os.path.basename(real_exe)
    try:
        out = subprocess.check_output(["ps", "-axo", "pid=,args="], text=True, stderr=subprocess.DEVNULL)
    except Exception:
        return mains, allp
    for line in out.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) < 2:
            continue
        try:
            pid = int(parts[0])
        except ValueError:
            continue
        args = parts[1]
        matched = any(args == p or args.startswith(p + " ") for p in candidates)
        if not matched and exe_name in args:
            exe_token = args.split(" ", 1)[0]
            if os.path.basename(exe_token) == exe_name and os.path.realpath(exe_token) == real_exe:
                matched = True
        if not matched:
            continue
        allp.append(pid)
        if "--type=" not in args:
            m = re.search(r"--remote-debugging-port=(\d+)", args)
            mains.append((pid, int(m.group(1)) if m else 0))
    return mains, allp


class WS:
    def __init__(self, port, path, timeout=5.0):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=timeout)
        self.buf = bytearray()
        self._id = 1
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        hs = (f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\n"
              f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode("ascii")
        self.sock.sendall(hs)
        while b"\r\n\r\n" not in self.buf:
            c = self.sock.recv(4096)
            if not c:
                raise ConnectionError("WS handshake closed")
            self.buf.extend(c)
        i = self.buf.index(b"\r\n\r\n") + 4
        hdr = bytes(self.buf[:i]).decode("latin1")
        del self.buf[:i]
        if " 101 " not in hdr.splitlines()[0]:
            raise ConnectionError("WS handshake failed: " + hdr.splitlines()[0])

    def close(self):
        try:
            self.sock.close()
        except Exception:
            pass

    def _read(self, n):
        while len(self.buf) < n:
            c = self.sock.recv(max(4096, n - len(self.buf)))
            if not c:
                raise EOFError("WS closed")
            self.buf.extend(c)
        o = bytes(self.buf[:n])
        del self.buf[:n]
        return o

    def _frame(self, op, payload):
        mask = os.urandom(4)
        ln = len(payload)
        h = bytearray([0x80 | (op & 0x0F)])
        if ln < 126:
            h.append(0x80 | ln)
        elif ln <= 0xFFFF:
            h.append(0x80 | 126)
            h.extend(struct.pack("!H", ln))
        else:
            h.append(0x80 | 127)
            h.extend(struct.pack("!Q", ln))
        h.extend(mask)
        self.sock.sendall(bytes(h) + bytes(b ^ mask[i & 3] for i, b in enumerate(payload)))

    def send(self, text):
        self._frame(0x1, text.encode("utf-8"))

    def recv(self, timeout=6.0):
        self.sock.settimeout(timeout)
        frag = []
        while True:
            b1, b2 = self._read(2)
            fin = (b1 & 0x80) != 0
            op = b1 & 0x0F
            ln = b2 & 0x7F
            if ln == 126:
                ln = struct.unpack("!H", self._read(2))[0]
            elif ln == 127:
                ln = struct.unpack("!Q", self._read(8))[0]
            masked = (b2 & 0x80) != 0
            mask = self._read(4) if masked else b""
            payload = self._read(ln) if ln else b""
            if masked:
                payload = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
            if op == 0x8:
                raise EOFError("close")
            if op == 0x9:
                self._frame(0xA, payload)
                continue
            if op == 0xA:
                continue
            frag.append(payload)
            if fin:
                return b"".join(frag).decode("utf-8", "replace")

    def call(self, method, params=None, timeout=10.0):
        i = self._id
        self._id += 1
        self.send(json.dumps({"id": i, "method": method, "params": params or {}}))
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError(f"CDP {method} timeout")
            msg = json.loads(self.recv(timeout=max(0.1, rem)))
            if msg.get("id") == i:
                if "error" in msg:
                    raise RuntimeError(f"CDP {method}: {msg['error']}")
                res = msg.get("result") or {}
                if "exceptionDetails" in res:
                    raise RuntimeError(f"JS exception: {res['exceptionDetails']}")
                return res


def ensure_injected(target, port, source, fp):
    is_swarm = is_swarm_target(target)
    if not is_target_page(target.get("url", "")) and not is_swarm:
        return "skip"
    ws_path = target.get("_ws_path") or validate_ws_url(target.get("webSocketDebuggerUrl", ""), port)
    ws = WS(port, ws_path)
    try:
        check = ("window.__antigravityZhPatchInstalled === true && "
                 "window.__observedDocument === document && "
                 "window.__antigravityZhPatchFingerprint === " + json.dumps(fp))
        try:
            r = ws.call("Runtime.evaluate", {"expression": check, "returnByValue": True}, timeout=3)
            if (r.get("result") or {}).get("value") is True:
                return "already"
        except Exception:
            pass
        wrapped = "window.__antigravityZhPatchRequestedFingerprint = " + json.dumps(fp) + ";\n" + source
        if is_swarm:
            host = urllib.parse.urlparse(target["url"]).hostname
            wrapped = (
                "(() => { if (location.protocol !== 'plugin:' || location.hostname !== "
                + json.dumps(host)
                + " || (location.pathname !== '/' && location.pathname !== '') || "
                "!document.querySelector('[data-testid=\"swarm-tabs\"]') || "
                "!document.querySelector('[data-testid=\"swarm-empty-state\"]')) return;\n"
                + wrapped
                + "\n})()"
            )
        else:
            try:
                ws.call("Page.enable", timeout=3)
            except Exception:
                pass
            ws.call("Page.addScriptToEvaluateOnNewDocument", {"source": wrapped}, timeout=3)
        ws.call("Runtime.evaluate", {"expression": wrapped, "awaitPromise": False}, timeout=15)
        verify = ws.call("Runtime.evaluate", {"expression": check, "returnByValue": True}, timeout=3)
        if (verify.get("result") or {}).get("value") is True:
            return "injected"
        return "none"
    finally:
        ws.close()


def select_free_port(ports=None):
    candidates = ports if ports else PREFERRED_PORTS
    for port in candidates:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.bind(("127.0.0.1", port))
            return port
        except OSError:
            pass
        finally:
            s.close()
    raise RuntimeError("候选调试端口均被占用: " + str(candidates))


def write_pidfile(pid_file):
    if not pid_file:
        return
    d = os.path.dirname(pid_file)
    if d:
        os.makedirs(d, exist_ok=True)
    with open(pid_file, "w", encoding="utf-8") as f:
        f.write(str(os.getpid()) + "\n")


def remove_pidfile(pid_file):
    if not pid_file:
        return
    try:
        if os.path.isfile(pid_file):
            with open(pid_file, encoding="utf-8") as f:
                if f.read().strip() == str(os.getpid()):
                    os.unlink(pid_file)
    except Exception:
        pass


def acquire_port(main_exe, ports=None):
    mains, allp = list_procs(main_exe)
    for _pid, dport in mains:
        if dport > 0:
            try:
                cdp_json("/json/version", dport)
                print(f"[信息] 附着已运行的调试实例 (端口 {dport})")
                return dport
            except Exception:
                pass
    if allp:
        print("[信息] 检测到 Antigravity 正在运行，正在退出以切换语言入口...")
        for pid in allp:
            try:
                os.kill(pid, signal.SIGTERM)
            except Exception:
                pass
        deadline = time.time() + 8.0
        while time.time() < deadline and list_procs(main_exe)[1]:
            time.sleep(0.25)
        if list_procs(main_exe)[1]:
            raise RuntimeError("Antigravity 未能自动退出，请保存工作并手动关闭后重试")
    port = select_free_port(ports)
    if not os.path.isfile(main_exe):
        raise RuntimeError("未找到可执行文件: " + main_exe)
    args = [main_exe, f"--remote-debugging-port={port}", "--remote-debugging-address=127.0.0.1"]
    proxy = (os.environ.get("AGY_ZH_PROXY") or os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy")
             or os.environ.get("HTTP_PROXY") or os.environ.get("http_proxy") or "")
    if proxy:
        args += [f"--proxy-server={proxy}", "--proxy-bypass-list=localhost;127.0.0.1;::1"]
    print(f"[信息] 启动 Antigravity 语言会话 (调试端口 {port})...")
    subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL, start_new_session=True, env=os.environ)
    deadline = time.time() + 25.0
    while time.time() < deadline and not stopping:
        try:
            cdp_json("/json/version", port, timeout=0.8)
            return port
        except Exception:
            time.sleep(0.3)
    raise RuntimeError(f"等待调试端口 {port} 就绪超时")


def run(app_dir, overlay_path, pid_file, ports=None):
    main_exe = os.path.join(app_dir, "antigravity-app")
    with open(overlay_path, "r", encoding="utf-8") as f:
        source = f.read()
    fp = hashlib.sha256(source.encode("utf-8")).hexdigest()[:16]
    signal.signal(signal.SIGTERM, _sig)
    signal.signal(signal.SIGINT, _sig)
    signal.signal(signal.SIGHUP, _sig)
    port = acquire_port(main_exe, ports)
    write_pidfile(pid_file)
    print(f"[成功] 已进入 Antigravity 监视状态 (端口 {port})")
    logged_errors = set()
    try:
        while not stopping:
            _mains, allp = list_procs(main_exe)
            if not allp:
                break
            try:
                targets = cdp_json("/json/list", port, timeout=1.0)
            except Exception:
                targets = []
            for t in targets:
                if t.get("type") in IGNORED_TYPES:
                    continue
                try:
                    t["_ws_path"] = validate_ws_url(t.get("webSocketDebuggerUrl", ""), port)
                except ValueError:
                    continue
                try:
                    ensure_injected(t, port, source, fp)
                except (ConnectionError, EOFError, TimeoutError, OSError):
                    pass
                except Exception as exc:
                    key = (t.get("id") or t.get("url") or "", str(exc))
                    if key not in logged_errors:
                        logged_errors.add(key)
                        sys.stderr.write(f"[警告] 注入目标失败 ({key[0]}): {key[1]}\n")
            time.sleep(1.0)
    finally:
        remove_pidfile(pid_file)
    print("[信息] Antigravity 已退出，监视结束")


def main():
    if len(sys.argv) < 4:
        sys.stderr.write("usage: linux_launcher.py <app_dir> <overlay.js> <pid_file> [port ...]\n")
        return 2
    ports = None
    if len(sys.argv) > 4:
        ports = [int(p) for p in sys.argv[4:]]
    try:
        run(sys.argv[1], sys.argv[2], sys.argv[3], ports)
    except Exception as exc:
        sys.stderr.write(f"[错误] {exc}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
