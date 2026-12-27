"""A stand-in for servers that keep talking: WebSockets, streams of events, and
answers that come bit by bit.
web_live.py FOLDER writes its port to FOLDER/web-port and what was asked to
FOLDER/asked.txt (method, path, origin, protocols, last event id).
/live is a page that tries all of it; its title says how it went:
"live socket events parts worker". Another server uses `answer(handler)`."""
import base64, hashlib, http.server, os, struct, sys, time

PAGE = b"""<!doctype html><title>live</title><p id=o></p><script>
const on = new Set(), good = (k) => { on.add(k); document.title = "live " + ["socket", "events", "parts", "worker"].filter((x) => on.has(x)).join(" "); };
const s = new WebSocket("/socket", ["other", "echo"]); let got = [];
s.binaryType = "arraybuffer";
s.onopen = () => { s.send("p\\u00e4rs"); s.send(new Uint8Array(70000).fill(7)); };
s.onmessage = (e) => { got.push(typeof e.data === "string" ? e.data : e.data.byteLength); if (got.length === 3) s.close(3000, "done"); };
s.onclose = (e) => { console.log("socket", s.protocol, got.join(), e.code, e.reason, e.wasClean); if (s.protocol === "echo" && got.join() === "p\\u00e4rs,70000,in parts" && e.code === 3000 && e.wasClean) good("socket"); };
const q = new EventSource("/events"), seen = [];
q.onmessage = (e) => { seen.push(e.lastEventId); if (seen.length === 4) { q.close(); console.log("events", seen.join()); if (seen.join() === "1,2,3,4") good("events"); } };
(async () => { const t = performance.now(), at = []; let n = 0; for await (const b of (await fetch("/drip")).body) { n += b.length; at.push(performance.now() - t); } console.log("parts", n, at.length); if (n === 5000 && at.at(-1) - at[0] > 300) good("parts"); })();
const w = new Worker("/worker.js"); w.onmessage = (e) => { console.log("worker", e.data); if (e.data === 42) good("worker"); }; w.onerror = (e) => console.log("worker failed:", e.message); w.postMessage(6);
</script>"""


def read(f, n):
    b = f.read(n)
    if len(b) < n: raise ConnectionError
    return b


def frame(op, body, last=True):
    n = len(body)
    return bytes([(0x80 if last else 0) | op]) + (bytes([n]) if n < 126 else b"\x7e" + struct.pack(">H", n) if n < 65536 else b"\x7f" + struct.pack(">Q", n)) + body


def socket(h):
    key = h.headers.get("Sec-WebSocket-Key", "")
    want = [x.strip() for x in h.headers.get("Sec-WebSocket-Protocol", "").split(",")]
    h.send_response(101)
    for k, v in (("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Sec-WebSocket-Accept", base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode())): h.send_header(k, v)
    if "echo" in want: h.send_header("Sec-WebSocket-Protocol", "echo")
    h.end_headers()
    whole, kind, n = b"", 0, 0
    h.close_connection = True
    while True:
        a, b = read(h.rfile, 2)
        size = b & 127
        if size == 126: size = struct.unpack(">H", read(h.rfile, 2))[0]
        elif size == 127: size = struct.unpack(">Q", read(h.rfile, 8))[0]
        if not b & 128: return  # (what a client sends is masked)
        mask = read(h.rfile, 4)
        body = bytes(c ^ mask[i & 3] for i, c in enumerate(read(h.rfile, size)))
        op = a & 15
        if op == 8: return h.wfile.write(frame(8, body))
        if op == 9: h.wfile.write(frame(10, body)); continue
        if op == 10: continue
        if op: kind = op
        whole += body
        if not a & 128: continue
        h.wfile.write(frame(kind, whole)); whole = b""; n += 1
        # A message in two frames with a ping between them
        if n == 2: h.wfile.write(frame(1, b"in ", False) + frame(9, b"?") + frame(0, b"parts"))


def answer(h):
    """True: this was one of ours."""
    p = h.path.split("?")[0]
    def begin(kind, **more):
        h.send_response(200); h.send_header("Content-Type", kind); h.send_header("Transfer-Encoding", "chunked")
        for k, v in more.items(): h.send_header(k.replace("_", "-"), v)
        h.end_headers()
    def part(b): h.wfile.write(b"%x\r\n" % len(b) + b + b"\r\n"); h.wfile.flush()
    def whole(kind, b):
        h.send_response(200); h.send_header("Content-Type", kind); h.send_header("Content-Length", str(len(b))); h.end_headers(); h.wfile.write(b)
    if p == "/live": whole("text/html; charset=utf-8", PAGE)
    elif p == "/worker.js": whole("text/javascript", b"importScripts('/seven.js');onmessage=e=>postMessage(e.data*seven)")
    elif p == "/seven.js": whole("text/javascript", b"var seven=7")
    elif p == "/socket" and h.headers.get("Upgrade", "").lower() == "websocket":
        try: socket(h)
        except (ConnectionError, OSError): pass
    elif p == "/events":
        # Two at a time; then it ends, and the page has to come again.
        first = int(h.headers.get("Last-Event-ID") or 0) + 1
        begin("text/event-stream", Cache_Control="no-store")
        try:
            part(b"retry: 100\r\n: hello\r\n\r\n")
            for i in (first, first + 1): part(b"id: %d\r\nda" % i); time.sleep(0.05); part(b"ta: x\r\n\r\n")
            part(b"")
        except OSError: h.close_connection = True
    elif p == "/drip":
        begin("application/octet-stream")
        try:
            for _ in range(5): part(b"x" * 1000); time.sleep(0.15)
            part(b"")
        except OSError: h.close_connection = True
    else: return False
    return True


if __name__ == "__main__":
    root = os.path.abspath(sys.argv[1])

    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def log_message(self, *a): pass
        def do_GET(self):
            with open(os.path.join(root, "asked.txt"), "a") as f:
                f.write("%s %s origin=%s protocols=%s last=%s\n" % (self.command, self.path, self.headers.get("Origin"), self.headers.get("Sec-WebSocket-Protocol"), self.headers.get("Last-Event-ID")))
            if not answer(self): self.send_error(404)

    s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H); s.daemon_threads = True
    with open(os.path.join(root, "web-port.tmp"), "w") as f: f.write(str(s.server_address[1]))
    os.replace(os.path.join(root, "web-port.tmp"), os.path.join(root, "web-port"))
    s.serve_forever()
