# Prometheus + Grafana Observability Example

This example builds `naati` from upstream `malotho/naati` with `naati-mod-vts` compiled in (`ADD_MODULES`), puts it in front of two weighted upstream backends (`backend-a` and `backend-b`), scrapes `/status/format/prometheus` with Prometheus, and opens a pre-provisioned Grafana dashboard automatically.

## What It Demonstrates

- **Drop-in `load_module` compatibility:** [nginx/nginx.conf](nginx/nginx.conf) keeps `load_module modules/ngx_http_vhost_traffic_status_module.so;` at the top level.
- **Separated data and status planes:** public traffic runs on port `8080`, while VTS endpoints run on port `8081` with `vhost_traffic_status_bypass_stats on;` so monitoring scrapes do not pollute traffic counters.
- **Multi-host, filter, upstream, and cache metrics:**
  - `vhost_traffic_status_filter_by_host on;` tracks each virtual host separately.
  - `vhost_traffic_status_filter_by_set_key $uri routes;` tracks per-route counters with a bounded node cap (`vhost_traffic_status_filter_max_node 64 routes;`).
  - Weighted `upstream app_pool` (`backend-a` weight 2, `backend-b` weight 1) plus standalone `/direct` (`::nogroups`).
  - Disk `proxy_cache` (`app_cache`) on `/cached` (`MISS` -> `HIT`).
- **Variables, quotas, and health bypass:**
  - `/vars` sets response headers from `$vts_request_counter` and `vhost_traffic_status_set_by_filter`.
  - `/quota` enforces a per-host request quota (`vhost_traffic_status_limit_traffic request:5 429;`).
  - `/healthz` uses `vhost_traffic_status_bypass_stats on;`.
- **Restart persistence:** `vhost_traffic_status_dump /var/lib/naati-vts/vts.db 2s;` stores counters and histograms in a Docker volume across restarts.
- **Live dashboards:** built-in VTS HTML dashboard (`:8081/status`), Prometheus (`:9090`), and auto-provisioned Grafana (`:3000`, anonymous viewer enabled).

## Quick Start

From this directory:

```sh
docker compose up --build -d
```

If ports `8080`, `8081`, `9090`, or `3000` are already in use on your machine, override them with environment variables (`NAATI_HTTP_PORT`, `NAATI_STATUS_PORT`, `PROMETHEUS_PORT`, `GRAFANA_PORT`):

```sh
NAATI_HTTP_PORT=18080 NAATI_STATUS_PORT=18081 docker compose up --build -d
NAATI_HTTP_PORT=18080 NAATI_STATUS_PORT=18081 ./validate.sh
```

Open in your browser:

- Built-in HTML dashboard: http://localhost:8081/status
- JSON metrics: http://localhost:8081/status/format/json
- Prometheus exposition: http://localhost:8081/status/format/prometheus
- Prometheus UI: http://localhost:9090
- Grafana dashboard (no login required): http://localhost:3000

Generate sample traffic:

```sh
curl -H "Host: app.local" http://localhost:8080/api/items
curl -H "Host: app.local" -i http://localhost:8080/cached
curl -H "Host: app.local" -i http://localhost:8080/vars
curl -H "Host: api.local" http://localhost:8080/api/orders
```

## End-to-End Validation

Run the included validation script (pure bash, `curl`, and Perl 5; no Python required):

```sh
./validate.sh
```

`validate.sh` checks:

1. `naati -V` reports `--add-module=/mod-vts` and `nginx -t` accepts `load_module`.
2. Multi-host routing, weighted upstream distribution, standalone upstream (`::nogroups`), disk proxy cache (`MISS` -> `HIT`), `$vts_*` / `set_by_filter` headers, quota enforcement (`429`), and `/healthz` stats bypass.
3. All VTS endpoints: HTML dashboard, JSON schema/counters, JSONP wrapper, Prometheus UTF-8 exposition, and `/status/control` (`status`, `reset`, `delete`).
4. Live Prometheus scraping (`health="up"`, zero parse errors) and PromQL queries across server, status code, filter, upstream, cache, and latency histogram metrics.
5. Grafana health, provisioned `naati-mod-vts` dashboard (10 panels), and live `/api/ds/query` execution against Prometheus.
6. Counter persistence in `/var/lib/naati-vts/vts.db` across `docker compose restart naati`.

## Pinning a Specific `naati` Ref

The Dockerfile defaults to `NAATI_REF=main`. To build against a specific tag or commit SHA:

```sh
docker compose build --build-arg NAATI_REF=c9f3add
```

## Clean Up

```sh
docker compose down -v
```
