#!/usr/bin/env python3
"""spark-telemetry -- live telemetry for the phobos/deimos DGX Spark pair.

Why this exists: neither Spark runs node_exporter, and nvidia-smi is the only
place per-node GPU utilisation/power lives, so VictoriaMetrics only ever sees
the engine's own counters. This collector fans the whole picture out from
phobos (rank 0's host): nvidia-smi locally and over ssh to deimos, the engine's
/health and /metrics, and the engine's request log through `docker logs -f`.

One sampler loop feeds every subscriber, so ten open dashboards cost one
nvidia-smi and one ssh per second, not ten.

  GET /         self-contained live page (EventSource on /stream)
  GET /stats    one JSON snapshot
  GET /stream   text/event-stream, one snapshot per second
  GET /health   {"status": "ok"} for the vhost probe

phobos is not nix-managed: this file and spark-telemetry.service are copied
there by hand; the repo keeps the copy worth reading.
"""

import json
import queue
import re
import shlex
import subprocess
import threading
import time
import urllib.error
import urllib.request
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

ENGINE = "http://127.0.0.1:8888"
WORKER = "ethernet@deimos.local"
PORT = 9110
HISTORY_S = 300
EVENTS_MAX = 80

GPU_Q = "name,utilization.gpu,temperature.gpu,power.draw,clocks.sm"

REMOTE = """nvidia-smi --query-gpu=%s --format=csv,noheader,nounits
echo '---'
grep -E '^(MemTotal|MemAvailable):' /proc/meminfo
cat /proc/loadavg
cut -d' ' -f1 /proc/uptime""" % GPU_Q

DONE = re.compile(
    r"done (chatcmpl-\w+) prompt=(\d+) cached=(\d+) thinking=(\w+) effort=(\w+) "
    r"tokens=(\d+) sha=\w+ finish=(\w+) rounds=(\d+) accepted=(\d+)/(\d+)"
)

_lock = threading.Lock()
_state: dict[str, Any] = {
    "serving": {},
    "nodes": [],
    "activity": deque(maxlen=EVENTS_MAX),
    "history": deque(maxlen=HISTORY_S),
    "flags": {},
    "container": "",
}
_subscribers = []


def run(cmd, timeout=4):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.stdout
    except Exception:
        return ""


def num(txt):
    txt = txt.strip()
    try:
        return float(txt)
    except ValueError:
        return None


def parse_gpu(text):
    out = []
    for line in text.strip().splitlines():
        parts = [p.strip() for p in line.split(",")]
        if len(parts) < 5 or "NVIDIA" not in parts[0]:
            continue
        out.append(
            {
                "name": parts[0],
                "util": num(parts[1]),
                "temp": num(parts[2]),
                "power": num(parts[3]),
                "clock": num(parts[4]),
            }
        )
    return out


def parse_host(text):
    total = avail = 0
    load = ""
    uptime_h = None
    for line in text.splitlines():
        if line.startswith("MemTotal:") or line.startswith("MemAvailable:"):
            k, _, rest = line.partition(":")
            try:
                v = int(rest.split()[0]) * 1024
            except (ValueError, IndexError):
                continue
            if k == "MemTotal":
                total = v
            else:
                avail = v
        elif len(line.split()) == 5 and line.split()[0].replace(".", "", 1).isdigit():
            load = line.split()[0]
        elif len(line.split()) == 1 and line.replace(".", "", 1).isdigit() and uptime_h is None:
            try:
                uptime_h = round(float(line) / 3600.0, 1)
            except ValueError:
                pass
    used = max(total - avail, 0)
    return {
        "mem_used_gib": round(used / 2**30, 1) if total else None,
        "mem_total_gib": round(total / 2**30, 0) if total else None,
        "mem_pct": round(100.0 * used / total, 1) if total else None,
        "load": load or None,
        "uptime_h": uptime_h,
    }


def get_json(url, timeout=2):
    with urllib.request.urlopen(url, timeout=timeout) as r:
        return json.load(r)


def serve_flags():
    out = run(["ps", "-eo", "args"], 3)
    for line in out.splitlines():
        if "tensorfold-native serve" not in line or "--port" not in line:
            continue
        try:
            toks = shlex.split(line)
        except ValueError:
            continue
        flags = {}
        i = 0
        while i < len(toks):
            t = toks[i]
            if t.startswith("--") and i + 1 < len(toks) and not toks[i + 1].startswith("--"):
                flags[t[2:]] = toks[i + 1]
                i += 2
                continue
            if t.startswith("--"):
                flags[t[2:]] = True
            i += 1
        return flags
    return {}


def find_container():
    # the container's Command is its entrypoint wrapper, so match the image:
    # every tensorfold rank runs an image named tensorfold-<model>:<tag>.
    out = run(["docker", "ps", "--format", "{{.Names}}|{{.Image}}"], 5)
    for line in out.splitlines():
        name, _, image = line.partition("|")
        if "tensorfold" in image:
            return name
    return ""


def parse_metrics(text):
    want = (
        "generation_tokens_total",
        "prompt_tokens_total",
        "device_memory_bytes",
        "device_memory_peak_bytes",
        "kv_cache_usage_ratio",
        "mtp_drafted_total",
        "mtp_accepted_total",
        "requests_running",
        "requests_waiting",
        "generation_tokens_running",
        "preemptions_total",
        "client_disconnections_total",
    )
    out = {}
    for line in text.splitlines():
        if not line.startswith("tensorfold:") or line.startswith("#"):
            continue
        name, _, val = line.partition(" ")
        name = name.split("{", 1)[0][len("tensorfold:") :]
        if name not in want:
            continue
        v = num(val)
        if v is None:
            continue
        out[name] = out.get(name, 0.0) + v
    return out


def engine():
    try:
        h = get_json(ENGINE + "/health")
    except Exception:
        return {}, {}
    try:
        with urllib.request.urlopen(ENGINE + "/metrics", timeout=2) as r:
            metrics = parse_metrics(r.read().decode("utf-8", "replace"))
    except Exception:
        metrics = {}
    return h, metrics


def node_local():
    gpus = parse_gpu(run(["nvidia-smi", f"--query-gpu={GPU_Q}", "--format=csv,noheader,nounits"], 3))
    host = parse_host(open("/proc/meminfo", encoding="utf-8").read() + "\n" + open("/proc/loadavg", encoding="utf-8").read() + "\n" + open("/proc/uptime", encoding="utf-8").read().split()[0])
    return {"host": "phobos", "up": True, "gpus": gpus, **host}


def node_remote():
    text = run(["ssh", "-F", "none", "-o", "BatchMode=yes", "-o", "ConnectTimeout=4", WORKER, REMOTE], 6)
    if not text.strip():
        return {"host": "deimos", "up": False, "gpus": [], "mem_used_gib": None, "mem_total_gib": None, "mem_pct": None, "load": None, "uptime_h": None}
    head, _, tail = text.partition("---")
    return {"host": "deimos", "up": True, "gpus": parse_gpu(head), **parse_host(tail)}


def activity_line(line):
    line = line.strip()
    m = DONE.search(line)
    if m:
        return {
            "kind": "done",
            "id": m.group(1),
            "prompt": int(m.group(2)),
            "cached": int(m.group(3)),
            "thinking": m.group(4) == "True",
            "effort": m.group(5),
            "tokens": int(m.group(6)),
            "finish": m.group(7),
            "rounds": int(m.group(8)),
            "accepted": int(m.group(9)),
            "drafted": int(m.group(10)),
        }
    low = line.lower()
    if low.startswith("info:"):
        # the engine's prompt-cache stats line carries the word "failed" as a
        # counter; it is not an error.
        return None
    if "error" in low or "refused" in low or "failed" in low or "broken" in low or "stalled" in low:
        return {"kind": "warn", "text": line[:240]}
    return None


def follow_logs():
    primed = False
    while True:
        name = find_container()
        with _lock:
            _state["container"] = name
        if not name:
            time.sleep(5)
            continue
        if not primed:
            # one shot of history so a fresh page is not blank until the next
            # request lands.
            for line in run(["docker", "logs", "--tail", "80", name], 8).splitlines():
                ev = activity_line(line)
                if ev:
                    ev["t"] = time.time()
                    with _lock:
                        _state["activity"].append(ev)
            primed = True
        try:
            proc = subprocess.Popen(
                ["docker", "logs", "-f", "--tail", "0", name],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                bufsize=1,
            )
        except Exception:
            time.sleep(5)
            continue
        for line in proc.stdout:
            ev = activity_line(line)
            if not ev:
                continue
            ev["t"] = time.time()
            with _lock:
                _state["activity"].append(ev)
        proc.wait()
        time.sleep(2)


def sampler():
    window = deque()
    while True:
        t = time.time()
        health, metrics = engine()
        local = node_local()
        remote = node_remote()
        flags = serve_flags()
        gen = metrics.get("generation_tokens_total", 0)
        # generation_tokens_total only moves when a request finishes, so a 1s
        # delta is mostly zero; a 5s window is the shortest honest rate.
        window.append((t, gen))
        while window and t - window[0][0] > 5:
            window.popleft()
        rate = None
        if len(window) > 1 and t - window[0][0] > 1:
            rate = round((gen - window[0][1]) / (t - window[0][0]), 1)
        mem = health.get("memory") or {}
        live = health.get("live") or {}
        pair = health.get("pair") or {}
        drafted = metrics.get("mtp_drafted_total", 0)
        accepted = metrics.get("mtp_accepted_total", 0)
        serving = {
            "model": health.get("model"),
            "models": health.get("model_ids") or [],
            "state": "ready" if health.get("status") == "ok" else "down",
            "warming": bool(health.get("warming")),
            "parallel": health.get("max_batch_size"),
            "context": int(flags["context"]) if str(flags.get("context", "")).isdigit() else None,
            "max_tokens": int(flags["max-tokens"]) if str(flags.get("max-tokens", "")).isdigit() else None,
            "thinking": bool(flags.get("thinking")) if "thinking" in flags else None,
            "effort": flags.get("reasoning-effort"),
            "backend": flags.get("backend"),
            "connections": live.get("connections"),
            "waiting": live.get("waiting"),
            "inflight_tokens": int(metrics.get("generation_tokens_running", 0)),
            "engine_tps": live.get("decode_tokens_per_second"),
            "prefill_tps": live.get("prefill_tokens_per_second"),
            "engine_mem_gib": round(mem.get("active", 0) / 2**30, 1) if mem.get("active") else None,
            "engine_mem_peak_gib": round(mem.get("peak", 0) / 2**30, 1) if mem.get("peak") else None,
            "tokens_total": int(metrics.get("generation_tokens_total", 0)),
            "prompt_total": int(metrics.get("prompt_tokens_total", 0)),
            "mtp_accept_pct": round(100.0 * accepted / drafted, 1) if drafted else None,
            "kv_pct": round(100.0 * metrics.get("kv_cache_usage_ratio", 0), 1),
            "preemptions": int(metrics.get("preemptions_total", 0)),
            "disconnects": int(metrics.get("client_disconnections_total", 0)),
            "tok_rate": rate,
            "pair": {
                "broken": bool(pair.get("broken")),
                "stalled": bool(pair.get("stalled")),
                "busy_ms": pair.get("busy_ms"),
                "stall_ms": pair.get("stall_ms"),
                "refused": pair.get("service_refused"),
                "failed": pair.get("pair_failed"),
            },
        }
        with _lock:
            _state["serving"] = serving
            _state["nodes"] = [local, remote]
            _state["flags"] = flags
            if rate is not None:
                _state["history"].append([round(t, 1), rate])
            snap = snapshot_locked(t)
            subs = list(_subscribers)
        for q in subs:
            try:
                q.put_nowait(snap)
            except queue.Full:
                pass
        time.sleep(max(0.0, 1.0 - (time.time() - t)))


def snapshot_locked(t):
    now = t
    events = []
    for ev in list(_state["activity"])[-30:]:
        ev = dict(ev)
        ev["ago"] = round(now - ev.pop("t", now), 1)
        events.append(ev)
    return {
        "ts": round(now, 1),
        "serving": _state["serving"],
        "nodes": _state["nodes"],
        "history": list(_state["history"])[-HISTORY_S:],
        "activity": events,
        "container": _state["container"],
    }


def snapshot():
    with _lock:
        return snapshot_locked(time.time())


PAGE = r"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>sparks</title>
<style>
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body { margin: 0; background: #0b0b0e; color: #e6e6ea;
         font: 13px/1.45 ui-monospace, "JetBrains Mono", Menlo, monospace; }
  .wrap { padding: 14px 16px 18px; max-width: 1100px; }
  h1 { font-size: 13px; letter-spacing: .18em; text-transform: uppercase;
       color: #76b900; margin: 0 0 2px; font-weight: 600; }
  .sub { color: #8b8b96; font-size: 12px; margin-bottom: 12px; }
  .grid { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
  .card { border: 1px solid #23232b; border-radius: 8px; padding: 10px 12px; background: #101014; }
  .card h2 { margin: 0 0 8px; font-size: 12px; letter-spacing: .12em; text-transform: uppercase; color: #b9b9c4; font-weight: 600; }
  .row { display: flex; justify-content: space-between; gap: 8px; }
  .big { font-size: 22px; font-weight: 600; color: #76b900; line-height: 1.15; word-break: break-word; }
  .unit { font-size: 11px; color: #8b8b96; }
  .bar { height: 6px; border-radius: 3px; background: #1d1d24; overflow: hidden; margin: 6px 0 2px; }
  .bar > i { display: block; height: 100%; background: #76b900; width: 0%; transition: width .3s linear; }
  .kv { display: grid; grid-template-columns: auto 1fr; gap: 2px 10px; font-size: 12px; }
  .kv b { color: #8b8b96; font-weight: 400; }
  .ok { color: #76b900; } .bad { color: #ff5c5c; } .warn { color: #ffb020; }
  #chart { width: 100%; height: 54px; display: block; }
  .feed { max-height: 260px; overflow: auto; font-size: 12px; }
  .feed div { padding: 3px 0; border-top: 1px solid #1b1b21; }
  .feed .t { color: #6f6f7a; }
  .muted { color: #8b8b96; }
</style></head>
<body><div class="wrap">
  <h1>sparks</h1>
  <div class="sub" id="headline">connecting...</div>

  <div class="grid">
    <div class="card">
      <h2>engine</h2>
      <div class="row"><div><div class="big" id="model">--</div>
        <div class="unit" id="modelmeta"></div></div>
        <div class="unit" id="state"></div></div>
      <div class="kv" style="margin-top:8px">
        <b>engine live</b><span><span id="tps" class="ok">0</span> tok/s</span>
        <b>finished 5s</b><span id="tpsnote">--</span>
        <b>in flight</b><span id="inflight">0</span>
        <b>waiting</b><span id="waiting">0</span>
        <b>vram</b><span id="vram">--</span>
        <b>kv</b><span id="kv">--</span>
        <b>draft accept</b><span id="mtp">--</span>
        <b>pair</b><span id="pair">--</span>
      </div>
      <canvas id="chart"></canvas>
    </div>

    <div class="card">
      <h2>nodes</h2>
      <div id="nodes"></div>
    </div>
  </div>

  <div class="card" style="margin-top:10px">
    <h2>activity <span class="muted" id="containername" style="text-transform:none;letter-spacing:0"></span></h2>
    <div class="feed" id="feed"><div class="muted">waiting for requests...</div></div>
  </div>
</div>
<script>
var hist = [], maxHist = 300;
function f(v, d) { return (v === null || v === undefined) ? "--" : Number(v).toFixed(d === undefined ? 1 : d); }
function esc(s) { return String(s === null || s === undefined ? "" : s).replace(/[<>&]/g, function (c) { return ({ "<": "&lt;", ">": "&gt;", "&": "&amp;" })[c]; }); }
function draw() {
  var c = document.getElementById("chart"), ctx = c.getContext("2d");
  var w = c.clientWidth, h = c.clientHeight;
  c.width = w * devicePixelRatio; c.height = h * devicePixelRatio;
  ctx.scale(devicePixelRatio, devicePixelRatio);
  ctx.clearRect(0, 0, w, h);
  if (hist.length < 2) return;
  var mx = Math.max(1, Math.max.apply(null, hist));
  ctx.strokeStyle = "#76b900"; ctx.lineWidth = 1.5; ctx.beginPath();
  for (var i = 0; i < hist.length; i++) {
    var x = (i / (maxHist - 1)) * w, y = h - (hist[i] / mx) * (h - 4) - 2;
    if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
  }
  ctx.stroke();
  ctx.fillStyle = "#6f6f7a"; ctx.font = "10px ui-monospace";
  ctx.fillText(mx.toFixed(0) + " tok/s", 2, 10);
}
function nodeCard(n) {
  var g = (n.gpus && n.gpus[0]) || {};
  var cls = n.up ? "ok" : "bad";
  var html = '<div class="row" style="margin-top:6px"><b class="' + cls + '">' + esc(n.host) + "</b><span class=\"unit\">" + (n.up ? "up" : "unreachable") + "</span></div>";
  html += '<div class="bar"><i style="width:' + Math.min(100, g.util || 0) + '%"></i></div>';
  html += '<div class="kv"><b>gpu</b><span>' + f(g.util, 0) + "% · " + f(g.temp, 0) + "C · " + f(g.power, 0) + "W</span>";
  html += "<b>clock</b><span>" + f(g.clock, 0) + "MHz</span>";
  html += "<b>mem</b><span>" + f(n.mem_used_gib) + " / " + f(n.mem_total_gib, 0) + " GiB (" + f(n.mem_pct, 0) + "%)</span>";
  html += "<b>load</b><span>" + esc(n.load || "--") + "</span>";
  html += "<b>uptime</b><span>" + f(n.uptime_h) + "h</span></div>";
  return html;
}
function render(s) {
  var sv = s.serving || {};
  document.getElementById("model").textContent = sv.model || "no engine";
  document.getElementById("modelmeta").textContent = [
    sv.context ? Math.round(sv.context / 1024) + "k ctx" : null,
    sv.parallel ? sv.parallel + " streams" : null,
    sv.thinking === true ? "thinking" : (sv.thinking === false ? "no thinking" : null),
    sv.effort ? "effort " + sv.effort : null
  ].filter(Boolean).join(" · ");
  var st = document.getElementById("state");
  st.className = sv.state === "ready" ? "unit ok" : "unit bad";
  st.textContent = sv.warming ? "warming" : (sv.state || "down");
  document.getElementById("tps").textContent = f(sv.engine_tps);
  document.getElementById("tpsnote").textContent = f(sv.tok_rate) + " tok/s";
  document.getElementById("inflight").textContent = f(sv.connections, 0) + " conns · " + f(sv.inflight_tokens, 0) + " tok";
  document.getElementById("waiting").textContent = f(sv.waiting, 0);
  document.getElementById("vram").textContent = f(sv.engine_mem_gib) + " GiB held" + (sv.engine_mem_peak_gib ? " (peak " + f(sv.engine_mem_peak_gib) + ")" : "");
  document.getElementById("kv").textContent = f(sv.kv_pct, 0) + "%";
  document.getElementById("mtp").textContent = sv.mtp_accept_pct === null || sv.mtp_accept_pct === undefined ? "--" : f(sv.mtp_accept_pct) + "%";
  var p = sv.pair || {};
  var pe = document.getElementById("pair");
  pe.textContent = p.broken ? "BROKEN" : (p.stalled ? "stalled" : "ok");
  pe.className = p.broken ? "bad" : (p.stalled ? "warn" : "ok");
  document.getElementById("headline").textContent =
    (sv.model || "no engine") + " · " + f(sv.engine_tps) + " tok/s · " +
    (sv.connections || 0) + " in flight (" + (sv.inflight_tokens || 0) + " tok) · " +
    (sv.waiting || 0) + " waiting · " + (s.container || "no container");
  document.getElementById("containername").textContent = s.container ? "· " + s.container : "";
  document.getElementById("nodes").innerHTML = (s.nodes || []).map(nodeCard).join("");
  hist = (s.history || []).map(function (p) { return p[1]; });
  if (hist.length > maxHist) hist = hist.slice(hist.length - maxHist);
  draw();
  var feed = document.getElementById("feed");
  var ev = s.activity || [];
  if (!ev.length) { feed.innerHTML = '<div class="muted">waiting for requests...</div>'; return; }
  feed.innerHTML = ev.slice().reverse().map(function (e) {
    if (e.kind === "warn") return '<div><span class="t">' + f(e.ago, 0) + 's</span> <span class="warn">' + esc(e.text) + "</span></div>";
    return '<div><span class="t">' + f(e.ago, 0) + "s</span> " +
      '<span class="ok">' + f(e.tokens, 0) + " tok</span> from " + f(e.prompt, 0) + " prompt (" + f(e.cached, 0) + " cached)" +
      " · " + (e.thinking ? "thinking/" + esc(e.effort) : "no thinking") +
      " · " + esc(e.finish) + " · draft " + f(e.accepted, 0) + "/" + f(e.drafted, 0) + "</div>";
  }).join("");
}
function connect() {
  var es = new EventSource("/stream");
  es.onmessage = function (m) { try { render(JSON.parse(m.data)); } catch (e) {} };
  es.onerror = function () { es.close(); setTimeout(connect, 2000); };
}
connect();
setInterval(function () { draw(); }, 1000);
window.addEventListener("resize", draw);
</script>
</body></html>
"""


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        pass

    def _send(self, body, ctype="application/json", code=200):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        if path == "/":
            self._send(PAGE.encode(), "text/html; charset=utf-8")
            return
        if path == "/health":
            self._send(b'{"status":"ok"}')
            return
        if path == "/stats":
            self._send(json.dumps(snapshot()).encode())
            return
        if path == "/stream":
            q = queue.Queue(maxsize=4)
            with _lock:
                _subscribers.append(q)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Accel-Buffering", "no")
            # chunked, so caddy passes each event straight through instead of
            # holding the body until the connection closes.
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            try:
                while True:
                    try:
                        snap = q.get(timeout=15)
                        payload = b"data: " + json.dumps(snap).encode() + b"\n\n"
                    except queue.Empty:
                        payload = b": keepalive\n\n"
                    self.wfile.write(b"%x\r\n" % len(payload) + payload + b"\r\n")
                    self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                with _lock:
                    if q in _subscribers:
                        _subscribers.remove(q)
            return
        self._send(b'{"error":"not found"}', code=404)


if __name__ == "__main__":
    threading.Thread(target=follow_logs, daemon=True).start()
    threading.Thread(target=sampler, daemon=True).start()
    time.sleep(1.5)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
