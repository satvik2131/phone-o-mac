#!/usr/bin/env python3
"""Phone-O-Mac: pick photos and videos on an Android phone and copy them to the Mac.

Talks to the phone with adb (USB debugging) and serves a local web UI.
Standard library only.
"""

import json
import os
import re
import secrets
import shlex
import shutil
import subprocess
import threading
import time
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

APP_DIR = Path(__file__).resolve().parent
CACHE_DIR = Path.home() / "Library" / "Caches" / "phone-o-mac"
DEFAULT_DEST = Path.home() / "Pictures" / "Phone-O-Mac"
PORT = int(os.environ.get("PORT", "8724"))
TOKEN = secrets.token_urlsafe(24)


def find_adb():
    for candidate in (
        os.environ.get("ADB"),
        shutil.which("adb"),
        str(Path.home() / "Library/Android/sdk/platform-tools/adb"),
        "/opt/homebrew/bin/adb",
    ):
        if candidate and os.access(candidate, os.X_OK):
            return candidate
    raise SystemExit("adb not found. Install it with: brew install android-platform-tools")


ADB = find_adb()


def adb(*args, timeout=60):
    # -d: only the USB device, so a running emulator is ignored.
    return subprocess.run([ADB, "-d", *args], capture_output=True, timeout=timeout)


# ---------------------------------------------------------------- phone

def usb_speed_mbps():
    try:
        out = subprocess.run(
            ["ioreg", "-p", "IOUSB", "-l", "-w0"], capture_output=True, text=True, timeout=5
        ).stdout
    except (OSError, subprocess.TimeoutExpired):
        return None
    for block in out.split("+-o "):
        if "SAMSUNG" in block.upper():
            m = re.search(r'"UsbLinkSpeed" = (\d+)', block)
            if m:
                return int(m.group(1)) // 1_000_000
    return None


def status():
    try:
        r = adb("get-state", timeout=10)
    except subprocess.TimeoutExpired:
        return {"state": "none", "usbMbps": usb_speed_mbps()}
    text = (r.stdout + r.stderr).decode(errors="replace")
    if r.returncode == 0 and "device" in r.stdout.decode(errors="replace"):
        state = "ready"
    elif "unauthorized" in text:
        state = "unauthorized"
    else:
        state = "none"
    return {"state": state, "usbMbps": usb_speed_mbps()}


ROW = re.compile(
    r"^Row: \d+ _id=(\d+), _size=(\d+|NULL), date_modified=(\d+|NULL), "
    r"media_type=(\d+), datetaken=(\d+|NULL), _data=(.*)$"
)

# id -> file record from the last scan. Only these files can be read or copied.
FILES = {}


def scan():
    """List every photo and video with one query against Android's media index."""
    query = (
        "content query --uri content://media/external/file "
        "--projection _id:_size:date_modified:media_type:datetaken:_data "
        "--where " + shlex.quote("media_type IN (1,3)")
    )
    r = adb("shell", query, timeout=180)
    out = r.stdout.decode(errors="replace")
    if r.returncode != 0 or (not out.startswith("Row:") and "No result" not in out):
        raise RuntimeError((r.stderr.decode(errors="replace") or out).strip()[:500])

    found = {}
    for line in out.splitlines():
        m = ROW.match(line.rstrip("\r"))
        if not m:
            continue
        fid, size, modified, kind, taken, path = m.groups()
        if size == "NULL" or int(size) == 0:
            continue
        modified = 0 if modified == "NULL" else int(modified)
        found[int(fid)] = {
            "id": int(fid),
            "path": path,
            "name": path.rsplit("/", 1)[-1],
            "folder": relative_path(path).rpartition("/")[0] or "(top level)",
            "size": int(size),
            "mtime": modified,
            "date": int(taken) if taken not in ("NULL", "0") else modified * 1000,
            "video": kind == "3",
        }
    FILES.clear()
    FILES.update(found)
    return found


def relative_path(path):
    return re.sub(r"^/storage/(emulated/\d+|[^/]+)/", "", path)


def target_for(dest, record):
    parts = [p for p in relative_path(record["path"]).split("/") if p not in ("", ".", "..")]
    return dest.joinpath(*parts)


def numbered(path, n):
    return path if n == 1 else path.with_name(f"{path.stem} ({n}){path.suffix}")


def resolve_target(dest, record):
    """Return (path, already_copied). Never overwrites a different file."""
    base = target_for(dest, record)
    n = 1
    while True:
        candidate = numbered(base, n)
        if not candidate.exists():
            return candidate, False
        if candidate.stat().st_size == record["size"]:
            return candidate, True
        n += 1


def parse_dest(raw):
    dest = Path(raw).expanduser() if raw else DEFAULT_DEST
    if not dest.is_absolute():
        raise ValueError("Destination must be a full path, such as ~/Pictures/Phone-O-Mac")
    return dest


# ---------------------------------------------------------------- thumbnails

THUMB_SLOTS = threading.Semaphore(4)


def thumbnail(record):
    cached = CACHE_DIR / f"{record['id']}-{record['size']}-{record['mtime']}.jpg"
    if cached.exists():
        return cached.read_bytes()
    kind = "video" if record["video"] else "images"
    uri = f"content://media/external/{kind}/media/{record['id']}/thumbnail"
    # Android keeps the thumbnails its gallery has already made. Reading one is
    # about ten times faster than asking `content` to produce it.
    ready = " ".join(
        f"/sdcard/{d}/.thumbnails/{record['id']}.jpg" for d in ("DCIM", "Pictures", "Movies")
    )
    with THUMB_SLOTS:
        data = adb("exec-out", f"cat {ready} 2>/dev/null", timeout=30).stdout
        if not data.startswith(b"\xff\xd8"):
            data = adb("exec-out", f"content read --uri {uri}", timeout=30).stdout
        if not data.startswith((b"\xff\xd8", b"\x89PNG")):
            data = exif_thumbnail(record)
    if data:
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        cached.write_bytes(data)
    return data


def exif_thumbnail(record):
    """Fallback: JPEGs carry a small preview near the start of the file."""
    if not record["name"].lower().endswith((".jpg", ".jpeg")):
        return None
    head = adb("exec-out", f"head -c 131072 {shlex.quote(record['path'])}", timeout=30).stdout
    start = head.find(b"\xff\xd8\xff", 2)
    end = head.find(b"\xff\xd9", start + 2) if start > 0 else -1
    return head[start : end + 2] if end > 0 else None


# ---------------------------------------------------------------- copying

class CopyJob:
    def __init__(self):
        self.lock = threading.Lock()
        self.cancel = threading.Event()
        self.proc = None
        self.part = None
        self.state = {"running": False}

    def start(self, records, dest):
        with self.lock:
            if self.state["running"]:
                raise RuntimeError("A copy is already running")
            self.cancel.clear()
            self.state = {
                "running": True,
                "total": len(records),
                "totalBytes": sum(r["size"] for r in records),
                "copied": 0,
                "skipped": 0,
                "doneBytes": 0,
                "movedBytes": 0,
                "current": "",
                "errors": [],
                "copiedIds": [],
                "started": time.time(),
                "finished": None,
                "cancelled": False,
                "dest": str(dest),
            }
        threading.Thread(target=self.run, args=(records, dest), daemon=True).start()

    def run(self, records, dest):
        s = self.state
        try:
            for record in records:
                if self.cancel.is_set():
                    break
                s["current"] = record["name"]
                try:
                    target, exists = resolve_target(dest, record)
                    if exists:
                        s["skipped"] += 1
                    else:
                        self.pull(record, target)
                        s["copied"] += 1
                        s["movedBytes"] += target.stat().st_size
                    s["copiedIds"].append(record["id"])
                except Exception as e:  # one bad file must not stop the rest
                    if self.cancel.is_set():
                        break
                    s["errors"].append(f"{record['name']}: {e}")
                    if status()["state"] != "ready":
                        s["errors"].append("Phone disconnected. Reconnect and press Copy again.")
                        break
                s["doneBytes"] += record["size"]
        finally:
            s["cancelled"] = self.cancel.is_set()
            s["finished"] = time.time()
            s["current"] = ""
            s["running"] = False

    def pull(self, record, target):
        target.parent.mkdir(parents=True, exist_ok=True)
        part = target.with_name(target.name + ".part")
        self.part = part
        try:
            self.proc = subprocess.Popen(
                [ADB, "-d", "pull", "-a", record["path"], str(part)],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
            if self.cancel.is_set():
                self.proc.kill()
            out = self.proc.communicate()[0].decode(errors="replace")
            if self.proc.returncode != 0 or not part.exists():
                raise RuntimeError(out.strip()[-300:] or "copy failed")
            got = part.stat().st_size
            if got != record["size"]:
                # The media index can be stale, so check the real file.
                r = adb("shell", f"stat -c %s {shlex.quote(record['path'])}")
                if r.stdout.decode().strip() != str(got):
                    raise RuntimeError("size mismatch, copy discarded")
            if record["mtime"]:
                os.utime(part, (record["mtime"], record["mtime"]))
            part.rename(target)
        finally:
            self.part = None
            if part.exists():
                part.unlink()

    def stop(self):
        self.cancel.set()
        if self.proc and self.proc.poll() is None:
            self.proc.kill()

    def progress(self):
        snapshot = dict(self.state)
        part = self.part
        try:
            partial = part.stat().st_size if part else 0
        except OSError:
            partial = 0
        if "started" in snapshot:
            elapsed = (snapshot["finished"] or time.time()) - snapshot["started"]
            snapshot["doneBytes"] += partial
            snapshot["bytesPerSec"] = (snapshot["movedBytes"] + partial) / max(elapsed, 0.001)
            snapshot["elapsed"] = elapsed
        return snapshot


JOB = CopyJob()


# ---------------------------------------------------------------- web server

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, code, body, ctype="application/json", cache=False):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "max-age=86400" if cache else "no-store")
        self.end_headers()
        self.wfile.write(body)

    def allowed(self, query):
        # Blocks other websites from driving this server through your browser.
        port = self.server.server_address[1]
        if self.headers.get("Host") not in (f"127.0.0.1:{port}", f"localhost:{port}"):
            return False
        token = self.headers.get("X-Token") or query.get("t", [""])[0]
        return secrets.compare_digest(token.encode(), TOKEN.encode())

    def do_GET(self):
        url = urlparse(self.path)
        query = parse_qs(url.query)
        port = self.server.server_address[1]
        if url.path == "/":
            if self.headers.get("Host") not in (f"127.0.0.1:{port}", f"localhost:{port}"):
                return self.send(403, {"error": "forbidden"})
            page = (APP_DIR / "index.html").read_text()
            page = page.replace("__TOKEN__", TOKEN).replace("__DEST__", "~/Pictures/Phone-O-Mac")
            return self.send(200, page.encode(), "text/html; charset=utf-8")
        if not self.allowed(query):
            return self.send(403, {"error": "forbidden"})
        try:
            if url.path == "/api/status":
                return self.send(200, status())
            if url.path == "/api/files":
                dest = parse_dest(query.get("dest", [""])[0])
                started = time.time()
                files = [
                    {**f, "done": resolve_target(dest, f)[1]} for f in scan().values()
                ]
                files.sort(key=lambda f: f["date"], reverse=True)
                return self.send(200, {"files": files, "seconds": time.time() - started})
            if url.path == "/api/progress":
                return self.send(200, JOB.progress())
            if url.path == "/thumb":
                record = FILES.get(int(query.get("id", ["0"])[0]))
                data = thumbnail(record) if record else None
                if not data:
                    return self.send(404, {"error": "no thumbnail"})
                return self.send(200, data, "image/jpeg", cache=True)
        except Exception as e:
            return self.send(500, {"error": str(e)})
        self.send(404, {"error": "not found"})

    def do_POST(self):
        url = urlparse(self.path)
        if not self.allowed({}):
            return self.send(403, {"error": "forbidden"})
        try:
            length = int(self.headers.get("Content-Length", 0))
            body = json.loads(self.rfile.read(length) or b"{}")
            if url.path == "/api/copy":
                records = [FILES[i] for i in body["ids"] if i in FILES]
                if not records:
                    raise ValueError("Nothing selected. Press Rescan and try again.")
                dest = parse_dest(body.get("dest"))
                dest.mkdir(parents=True, exist_ok=True)
                needed = sum(r["size"] for r in records if not resolve_target(dest, r)[1])
                if needed > shutil.disk_usage(dest).free:
                    raise ValueError("Not enough free space on the Mac for this selection")
                JOB.start(records, dest)
                return self.send(200, {"ok": True})
            if url.path == "/api/cancel":
                JOB.stop()
                return self.send(200, {"ok": True})
            if url.path == "/api/reveal":
                subprocess.run(["open", str(parse_dest(body.get("dest")))], check=False)
                return self.send(200, {"ok": True})
        except Exception as e:
            return self.send(400, {"error": str(e)})
        self.send(404, {"error": "not found"})


def main():
    try:
        server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    except OSError:
        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    address = f"http://127.0.0.1:{server.server_address[1]}/"
    print(f"Phone-O-Mac is running at {address}\nPress Ctrl+C to quit.", flush=True)
    if not os.environ.get("NO_OPEN"):
        webbrowser.open(address)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        JOB.stop()


if __name__ == "__main__":
    main()
