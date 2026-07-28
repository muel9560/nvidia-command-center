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

## License

[MIT](LICENSE)
