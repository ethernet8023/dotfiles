# sparks telemetry

Live GPU/system/serving telemetry for the phobos + deimos DGX Spark pair, so
`home.packet.dog` can show what the pair is doing instead of just whether it
answers.

`spark-telemetry.py` runs **on phobos** (rank 0's host) as `ethernet`. phobos and
deimos are not nix-managed, so this file is copied there by hand; the repo keeps
the copy worth reading.

What it reads:

- `nvidia-smi` on phobos, and the same query over `ssh ethernet@deimos.local`
  (key-based, `-F none`) for deimos -- neither Spark runs node_exporter, so this
  is the only per-node GPU utilisation/power source there is.
- the engine's own `/health` and `/metrics` on `127.0.0.1:8888`, plus its
  `serve` flags out of `ps` (model, context, streams, thinking mode).
- the engine's request log through `docker logs -f`, parsed into a rolling feed
  of completions (prompt/cached/generated tokens, thinking, finish, draft
  acceptance).

Endpoints: `/` live page (SSE client), `/stats` one JSON snapshot, `/stream`
`text/event-stream` one snapshot per second, `/health` for the vhost probe.
One sampler loop feeds every subscriber, so N dashboards cost one `nvidia-smi`
and one ssh per second, not N.

## install / update on phobos

    ssh -F none ethernet@phobos.local 'mkdir -p ~/spark-telemetry'
    scp -F none sparks/spark-telemetry.py ethernet@phobos.local:spark-telemetry/
    ssh -F none ethernet@phobos.local 'sudo cp sparks/spark-telemetry.service /etc/systemd/system/ 2>/dev/null || true'

The unit file lives in `/etc/systemd/system/spark-telemetry.service`:

    sudo install -m 0644 spark-telemetry.service /etc/systemd/system/
    sudo systemctl daemon-reload
    sudo systemctl enable --now spark-telemetry

## verify

    curl -sS http://192.168.2.159:9110/stats | head -c 400
    curl -sSN http://192.168.2.159:9110/stream | head -2

`bellona`'s `homelab-api` reads `/stats` over the house LAN, and the vhost
`sparks.packet.dog` (registry entry `me.bellona.apps.sparks`, host
`192.168.2.159`) serves the live page behind authelia.
