# Prometheus + Grafana Observability Example

This example runs the hardened non-root `naati` + `naati-mod-vts` image (`docker/Dockerfile.unprivileged`, UID 101, read-only rootfs, all Linux capabilities dropped) in front of two weighted upstream backends (`backend-a` and `backend-b`), scrapes `/status/format/prometheus` with Prometheus, evaluates alerting rules, and opens a pre-provisioned Grafana dashboard.

## Production Patterns Demonstrated

- **Pinned, immutable builds:** [docker/Dockerfile.unprivileged](../../docker/Dockerfile.unprivileged) pins `malotho/naati` to an exact commit SHA ([NAATI_REF](../../NAATI_REF)). In production, replace `build:` in [docker-compose.yml](docker-compose.yml) with the prebuilt multi-arch release image `ghcr.io/malotho/naati-mod-vts:0.1.0-unprivileged`.
- **Non-root, read-only container runtime:** `naati` and both upstream backends run as UID `101` with `read_only: true`, `no-new-privileges:true`, and `cap_drop: [ALL]`, mounting only `/tmp`, `/var/cache/nginx`, and `/var/lib/naati-vts` writable.
- **Drop-in `load_module` compatibility:** [nginx/nginx.conf](nginx/nginx.conf) keeps `load_module modules/ngx_http_vhost_traffic_status_module.so;` at the top level.
- **Separated data and metrics planes with locked `/status/control`:** public traffic runs on port `8080`, metrics run on port `8081` with `vhost_traffic_status_bypass_stats on;`, and `location ~* ^/status/control { deny all; }` blocks destructive remote resets/deletes with HTTP `403`.
- **Bounded cardinality via `map` normalization:** raw paths like `/api/items/101` and `/api/items/102` are collapsed by `map $uri $route_group` into `api_items` before entering `vhost_traffic_status_filter_by_set_key $route_group routes;` (guarded by `vhost_traffic_status_filter_max_node 64 routes;`).
- **Upstreams, cache, variables, quotas, and health bypass:**
  - Weighted `upstream app_pool` (`backend-a` weight 2, `backend-b` weight 1) plus standalone `/direct` (`::nogroups`).
  - Disk `proxy_cache` (`app_cache`) on `/cached` (`MISS` -> `HIT`).
  - `/vars` exposes `$vts_request_counter` and `vhost_traffic_status_set_by_filter` in response headers.
  - `/quota` enforces a per-host request quota (`429`).
  - `/healthz` uses `vhost_traffic_status_bypass_stats on;`.
- **Prometheus alerting rules:** [prometheus/alerts.yml](prometheus/alerts.yml) defines `NaatiVtsTargetDown`, `NaatiVtsHigh5xxRate`, `NaatiVtsHighLatencyP99`, and `NaatiVtsShmUsageHigh`.
- **Restart persistence:** `vhost_traffic_status_dump /var/lib/naati-vts/vts.db 2s;` stores counters and histograms in a Docker volume across restarts. (In stateless Kubernetes deployments, most teams omit `vts.db` and rely on Prometheus `rate()` handling counter resets; see [../kubernetes](../kubernetes/).)

> Note: Grafana has anonymous viewer access enabled in `docker-compose.yml` for local evaluation. Enable authentication before exposing Grafana outside localhost.

## Quick Start

From this directory:

```sh
docker compose up --build -d
```

If ports `8080`, `8081`, `9090`, or `3000` are already in use on your machine, override them with environment variables (`NAATI_HTTP_PORT`, `NAATI_STATUS_PORT`, `PROMETHEUS_PORT`, `GRAFANA_PORT`):

```sh
NAATI_HTTP_PORT=18080 NAATI_STATUS_PORT=18081 PROMETHEUS_PORT=19090 GRAFANA_PORT=13000 docker compose up --build -d
NAATI_HTTP_PORT=18080 NAATI_STATUS_PORT=18081 PROMETHEUS_PORT=19090 GRAFANA_PORT=13000 ./validate.sh
```

Open in your browser:

- Built-in HTML dashboard: http://localhost:8081/status
- JSON metrics: http://localhost:8081/status/format/json
- Prometheus exposition: http://localhost:8081/status/format/prometheus
- Prometheus UI & Alerts: http://localhost:9090/alerts
- Grafana dashboard: http://localhost:3000

Generate sample traffic:

```sh
curl -H "Host: app.local" http://localhost:8080/api/items/101
curl -H "Host: app.local" -i http://localhost:8080/cached
curl -H "Host: app.local" -i http://localhost:8080/vars
curl -H "Host: api.local" http://localhost:8080/api/orders/501
```

## End-to-End Validation

Run the included validation script (pure bash, `curl`, and Perl 5; no Python required):

```sh
./validate.sh
```

`validate.sh` checks:

1. Container runs as UID `101` (`read_only: true`), `naati -V` reports `--add-module=/mod-vts`, and `nginx -t` accepts `load_module`.
2. Multi-host routing, `map`-normalized route grouping (`/api/items/101..106` -> `api_items`), weighted upstream distribution, standalone upstream (`::nogroups`), disk proxy cache (`MISS` -> `HIT`), `$vts_*` / `set_by_filter` headers, quota enforcement (`429`), and `/healthz` stats bypass.
3. VTS HTML dashboard (no `innerHTML`), JSON schema/counters/histograms, JSONP wrapper, UTF-8 Prometheus exposition, and HTTP `403` on `/status/control?cmd=delete&group=*`.
4. Live Prometheus scraping (`health="up"`, zero parse errors), 7 PromQL assertions, and all 4 alert rules loaded cleanly.
5. Grafana health, provisioned 10-panel `naati-mod-vts` dashboard, live `/api/ds/query` execution, and all 12 panel PromQL queries passing with zero errors.
6. Counter persistence in `/var/lib/naati-vts/vts.db` across `docker compose restart naati`.

## Clean Up

```sh
docker compose down -v
```
