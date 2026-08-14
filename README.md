# nvidia-command-center

Docker packaging for the NVIDIA Command Center — a GPU fleet dashboard forked from
[sparky-command-center](https://github.com/tonyd2wild/sparky-command-center/).

The app itself is a single Python file with no third-party dependencies. It polls
each GPU node over SSH (`nvidia-smi`, `hwmon`, `free`), scrapes each model's
Prometheus `/metrics`, and serves one page on port 8890. This repo wraps that in a
container you can run from a checkout or pull from a registry.

## Quick start

```bash
make init            # .env + config.json from the templates
$EDITOR .env         # DOMAIN, SSH_KEY_FILE
$EDITOR config.json  # your nodes, models, and optional switch
make prod
make logs
```

The dashboard comes up at `https://$DOMAIN/` behind Caddy, and on
`http://127.0.0.1:8890/` directly.

## What you have to set

Only two values have no usable default:

| Variable | Why |
| --- | --- |
| `DOMAIN` | Hostname registered with caddy-docker-proxy. Compose refuses to start without it. |
| `SSH_KEY_FILE` | Host path to the key used to poll every node. Mounted read-only. |

Everything else in `.env.example` ships with a working default.

### SSH key ownership

openssh rejects an identity file owned by neither root nor the calling user, and
the container runs as uid `10001`. So the mounted key must be either:

- **root-owned, mode 0600** — works with any `APP_UID`, and is the easy path, or
- **owned by `APP_UID`/`APP_GID`** — set those in `.env` to your `id -u` / `id -g`,
  then `make rebuild` (they're build args).

Everything else is read-only. The single writable path is the `nvcc-data` volume
at `/data`, which holds the token-tracker store and `known_hosts`.

### Ports

`server.port` in `config.json` is where the app actually listens. `APP_PORT` in
`.env` mirrors it for the port mapping, the Caddy upstream, and the container
healthcheck — keep the two in sync. `BIND_ADDRESS` defaults to `127.0.0.1`, so
the published port is loopback-only and public access goes through Caddy. Set it
to `0.0.0.0` to expose the dashboard directly.

## Dev and prod

One flag in `.env`:

```bash
COMPOSE_PROFILES=prod   # baked image
COMPOSE_PROFILES=dev    # server.py bind-mounted, no rebuild between edits
```

Run one or the other, never both — they claim the same `DOMAIN` on the shared
caddy fabric, and caddy-docker-proxy binds whichever container started last.

```bash
make dev       # start the dev container
make watch     # foreground: sync edits + restart on save
make restart   # or reload manually
```

## Running from a registry

Point `IMAGE` at a published tag and compose pulls instead of building:

```bash
IMAGE=ghcr.io/muel9560/nvidia-command-center:2026-07-24
```

To publish, set `IMAGE_REGISTRY` in `.env` and run `make push`. It tags twice —
today's date and `IMAGE_TAG` — because this image tracks a config surface rather
than a semver API.

## Without Caddy

The compose file joins the external `caddy` network. On a host that doesn't have
it, `make net` creates it, the `caddy.*` labels go unread, and the dashboard is
reachable on the published host port.

## Targets

```
make help
```

| | |
| --- | --- |
| `init` | Create `.env` + `config.json` from templates (never overwrites) |
| `prod` / `dev` | Start the respective stack |
| `watch` | Sync source edits into the dev container |
| `down` / `logs` / `ps` / `restart` / `shell` | The usual |
| `build` / `rebuild` | Build without starting; `rebuild` is `--no-cache` |
| `health` | `GET /healthz` on the published port |
| `push` | Build, tag, push to `IMAGE_REGISTRY` |
| `clean` | Down + remove volumes (this drops banked token history) |

## Configuration reference

`config.example.json` is annotated inline via its `_help` block, and the upstream
[sparky-command-center README](https://github.com/tonyd2wild/sparky-command-center/)
documents every field in full. The container-specific differences:

| Field | Container value | Why |
| --- | --- | --- |
| `server.bind` | `0.0.0.0` | The container's own loopback isn't reachable from the host |
| `ssh.default_key` | `/home/nvcc/.ssh/id_ed25519` | Where `SSH_KEY_FILE` gets mounted |
| `server.token_store` | `/data/token_usage.json` | Survives container replacement |
| `ssh.options.UserKnownHostsFile` | `/data/known_hosts` | Needs a writable path |

### Model endpoints behind a LiteLLM proxy

Besides vLLM and llama.cpp, a model entry can point at a LiteLLM proxy — useful
when one proxy already fronts every engine on the fleet, or when the engine
itself exposes no metrics (Ollama has no `/metrics` at all). Enable it on the
proxy side:

```yaml
litellm_settings:
  callbacks: ["prometheus"]
```

It has to be `callbacks`. Putting `prometheus` in `success_callback` mounts
`/metrics` but never instantiates the logger, so the endpoint comes up serving
nothing but `litellm_in_flight_requests`.

Then point a model at the proxy and name the served model:

```json
{ "label": "qwen3-vl:8b", "endpoint": "http://litellm.example.local:4000",
  "port": 4000, "model": "qwen3-vl:8b" }
```

Omit `model` to total every model behind the proxy into a single card.

Two limits worth knowing before you read the card: kv cache %, running and
waiting stay blank, because a proxy cannot see inside the engine — and TTFT is
only recorded for **streamed** requests, so a fleet that only makes blocking
calls will show tok/s but no TTFT.

### Exporting to Prometheus / InfluxDB

`/metrics` serves the dashboard's own numbers in Prometheus exposition format,
for a scraper to pull into long-term storage. Nothing is pushed: the app never
holds a database credential, never buffers on failure, and a storage outage
cannot affect the dashboard. Two working Telegraf configs ship in `examples/`:

| File | Use when |
| --- | --- |
| `examples/telegraf.conf` | Telegraf's only job is this exporter — a container or dedicated agent |
| `examples/telegraf.d/nvcc.conf` | The host already runs Telegraf; drop into `/etc/telegraf/telegraf.d/` |

They are the same input. The drop-in omits `[agent]` and `[global_tags]` because
Telegraf merges the directory into one config, and a second `[agent]` table logs
`Overlapping settings in multiple agent tables are not supported` and then
silently ignores the values. The drop-in sets its interval on the input instead,
where it is well defined, and drops the `host` tag — on a shared agent that is
the machine running Telegraf, not the GPU host.

| Setting | Where | Default |
| --- | --- | --- |
| `server.metrics_export` | `config.json` | `true` |
| `server.metrics_cpu_sensors` | `config.json` | `false` — one series per hwmon sensor, 7 on a DGX Spark |
| `METRICS_ALLOW_FROM` | `.env` | `private_ranges` — who may reach `/metrics` through Caddy |

Everything is `nvcc_`-prefixed and uses base units (`_celsius`, `_watts`,
`_bytes`, `_hertz`, `_seconds`, `_ratio`). **A reading of `[N/A]` emits no
sample at all** rather than a zero — so a GB10, which reports no power limit,
VRAM figures or fan speed, produces 4 GPU series where a discrete card produces
9. Grafana shows a gap; it does not show a GPU running at 0 W.

Two token counters, answering different questions:

- `nvcc_model_tokens_total` resets when the dashboard restarts. Ordinary counter
  semantics — use it for `rate()`.
- `nvcc_model_tokens_lifetime_total` comes from the banked store and survives
  restarts of both the dashboard and the inference server. Use it for totals. It
  carries no `engine` label, so moving a model between engines doesn't split it.

For a proxy endpoint, per-model series come from **every model the proxy has
served**, not from the configured cards (`server.metrics_discover_models`,
default `true`). Cards are curated for the UI; the model nobody made a card for
is exactly the one whose history you'll wish you had. A model appears the first
time it is called, with no config change, and stops being exported if its series
disappears upstream.

Discovered series are keyed on the **backend** model, so aliases routed to one
backend collapse into a single series, and they carry **no `node` label** — a
proxy can front several hosts and its metrics don't say which one served a
request. The card still reports `nvcc_model_up`, which is about the endpoint.
Because a card and discovery never emit the same label set, summing across
`model` gives the real total rather than double.

### Dashboards

`grafana/` ships two Flux dashboards for these metrics — fleet health (nodes,
GPUs, temps, memory) and model serving (rates, TTFT, token totals). See
[grafana/README.md](grafana/README.md) for import steps and for the handful of
empty-looking panels that are correct rather than broken.

## License

[MIT](LICENSE)
