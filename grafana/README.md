# Grafana dashboards

Two dashboards for the metrics `server.py` exposes on `/metrics` and Telegraf
writes to InfluxDB. Both are Flux, and both follow the conventions used by the
rest of this Grafana: a `datasource` template variable rather than a baked-in
UID, and a `bucket` variable driven by `buckets()`.

| File | Covers |
| --- | --- |
| `nvcc-fleet-health.json` | Node reachability, GPU temp/power/utilization/clock, CPU temp, system memory |
| `nvcc-model-serving.json` | Decode and prefill rates, TTFT, token throughput and totals per model |

## Import

```
Dashboards → New → Import → Upload JSON file
```

Then pick your InfluxDB datasource and confirm **Bucket** (defaults to
`telegraf`). Nothing else needs setting.

Or from the API:

```bash
curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" -H 'Content-Type: application/json' \
  -d "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));d.pop("id",None);print(json.dumps({"dashboard":d,"overwrite":True}))' nvcc-fleet-health.json)" \
  "$GRAFANA_URL/api/dashboards/db"
```

## Things that look like bugs but aren't

**Missing GPU series.** The exporter emits no sample where a reading is `[N/A]`
rather than a zero. A DGX Spark reports 4 of the 9 possible GPU fields — no
power limit, VRAM, fan speed or memory clock — so those panels have nothing to
draw. A gap is the hardware being honest.

**System memory near 100%.** On a GB10 that is unified memory: model weights
share the pool with system RAM, so it sits high whenever anything is loaded.
That panel deliberately carries no warning thresholds for exactly this reason.

**A model with no data.** A proxy creates no counter series for a model until
its first request, so a model nobody has called has nothing to plot. History
starts when traffic does and cannot be backfilled.

**TTFT missing, or enormous.** It is only recorded for *streamed* requests, so a
caller that doesn't stream shows throughput but no TTFT. The first value after a
cold model load includes the load itself — tens of seconds is normal there.

## Two naming schemes on the model dashboard

`nvcc_model_up` comes from the **configured cards** in `config.json`, including
any aggregate card. Every other model panel comes from **auto-discovery**: one
series per model the proxy actually served, keyed on the *backend* model name.

Those differ wherever an alias differs from its backend — LiteLLM routes
`qwen2.5-vl:7b` to `qwen2.5vl:7b`. Aliases collapse into one series under the
backend name, which is what makes "how much work did this model do" answerable
without double counting.

## A tag collision worth knowing about

If your Telegraf carries a global `model` tag for the host's hardware model, it
lands on every nvcc series that doesn't have its own `model` label — so GPU and
host panels may show `model=R610` or similar, which has nothing to do with an
LLM. The `Model` variable on the serving dashboard is scoped to `nvcc_model_*`
so only LLM names appear there.

Likewise `host` is the machine running Telegraf, **not** the GPU host. `node` is
the GPU host.
