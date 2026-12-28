"""A local stand-in for Google Drive's upload API, with failures on request.

Prints its port. Names starting with these words fail once: drop (connection closes halfway),
busy (503), limited (403 rate limit), expire (drops halfway, then forgets the session).
A download of a name starting with cut closes halfway through one part, and slow trickles. GET /stats reports what arrived. DRIVE_LATENCY adds seconds to every reply, and DRIVE_RATE limits
all connections together to that many bytes per second.
"""
import hashlib, json, os, re, threading, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

lock = threading.Lock()
files, contents, sessions, failed, links = {}, {}, {}, set(), set()
stats = {"received": 0, "opened": 0, "resumed": 0, "tokens_on_session": 0, "sent": 0}
latency = float(os.environ.get("DRIVE_LATENCY", "0"))
rate = float(os.environ.get("DRIVE_RATE", "0"))
link = {"free": 0.0}


def pace(count):
    """Waits until the shared connection could have carried these bytes."""
    if rate:
        with lock:
            link["free"] = max(link["free"], time.time()) + count / rate
            until = link["free"]
        time.sleep(max(0, until - time.time()))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def reply(self, status, body=None, headers=None):
        time.sleep(latency)
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def first(self, name, word):
        with lock:
            if not name.startswith(word) or name in failed:
                return False
            failed.add(name)
            return True

    def store(self, meta, data):
        item = {"id": uuid.uuid4().hex, "name": meta["name"], "mimeType": meta["mimeType"], "size": str(len(data)),
                "sha256Checksum": hashlib.sha256(data).hexdigest(), "appProperties": meta["appProperties"],
                "createdTime": "2026-01-01T00:00:00.000Z"}
        with lock:
            files[item["id"]] = item
            contents[item["id"]] = data
        return item

    def do_GET(self):
        if self.path == "/stats":
            return self.reply(200, {**stats, "files": len(files), "links": len(links), "names": [f["name"] for f in files.values()]})
        item = files.get(self.path.split("?")[0].rsplit("/", 1)[-1])
        if item and "alt=media" in self.path:
            return self.media(item)
        self.reply(200, {**item, "trashed": False}) if item else self.reply(404, {})

    def media(self, item):
        time.sleep(latency)
        with lock:
            links.add(self.client_address)
        data = contents[item["id"]]
        span = re.match(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if span:
            first, last = int(span[1]), min(int(span[2]), len(data) - 1)
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {first}-{last}/{len(data)}")
            data = data[first:last + 1]
        else:
            self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        cut = self.first(item["name"], "cut")
        if cut:
            data = data[:len(data) // 2]
        for at in range(0, len(data), 1 << 16):
            chunk = data[at:at + (1 << 16)]
            pace(len(chunk))
            if item["name"].startswith("slow"):
                time.sleep(0.03)
            with lock:
                stats["sent"] += len(chunk)
            self.wfile.write(chunk)
        if cut:
            self.close_connection = True
            self.connection.close()

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        pace(len(body))
        if "uploadType=resumable" in self.path:
            meta, key = json.loads(body), uuid.uuid4().hex
            with lock:
                sessions[key] = {"meta": meta, "data": bytearray(), "item": None}
                stats["opened"] += 1
            return self.reply(200, None, {"Location": f"http://127.0.0.1:{self.server.server_port}/session/{key}"})
        boundary = b"--" + self.headers["Content-Type"].split("boundary=")[1].encode()
        parts = body.split(boundary)
        meta = json.loads(parts[1].split(b"\r\n\r\n", 1)[1])
        if self.first(meta["name"], "busy"):
            return self.reply(503, {})
        if self.first(meta["name"], "limited"):
            return self.reply(403, {"error": {"errors": [{"reason": "userRateLimitExceeded"}]}})
        if meta["name"].startswith("refused"):
            return self.reply(403, {"error": {"errors": [{"reason": "storageQuotaExceeded"}]}})
        stats["received"] += len(body)
        self.reply(200, self.store(meta, parts[2].split(b"\r\n\r\n", 1)[1][:-2]))

    def do_PUT(self):
        key = self.path.rsplit("/", 1)[-1]
        if "Authorization" in self.headers:
            stats["tokens_on_session"] += 1
        length, session = int(self.headers.get("Content-Length", 0)), sessions.get(key)
        if session is None:
            self.rfile.read(length)
            return self.reply(404, {})
        name, held = session["meta"]["name"], session["data"]
        span = self.headers["Content-Range"]
        if span.startswith("bytes */"):
            if session["item"]:
                return self.reply(200, session["item"])
            return self.reply(308, None, {"Range": f"bytes=0-{len(held) - 1}"} if held else {})
        start, last, total = map(int, re.match(r"bytes (\d+)-(\d+)/(\d+)", span).groups())
        assert start == len(held), "Upload continued at the wrong byte."
        if start:
            stats["resumed"] += 1
        stop = length
        expire = self.first(name, "expire")
        if expire or self.first(name, "drop"):
            stop = length // 2
        got = 0
        while got < stop:
            chunk = self.rfile.read(min(1 << 18, stop - got))
            if not chunk:
                break
            pace(len(chunk))
            held += chunk
            got += len(chunk)
            with lock:
                stats["received"] += len(chunk)
        if stop < length:
            if expire:
                del sessions[key]
            self.close_connection = True
            self.connection.close()
            return
        if len(held) < total:
            return self.reply(308, None, {"Range": f"bytes=0-{len(held) - 1}"})
        session["item"] = self.store(session["meta"], bytes(held))
        if self.first(name, "unanswered"):
            self.close_connection = True
            self.connection.close()
            return
        self.reply(200, session["item"])


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
print(server.server_port, flush=True)
server.serve_forever()
