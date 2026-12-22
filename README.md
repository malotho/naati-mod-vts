# naati-mod-vts

Pure-Goose virtual host traffic status module for [naati](https://github.com/malotho/naati), targeting 1:1 drop-in compatibility with [vozlt/nginx-module-vts v0.2.7](https://github.com/vozlt/nginx-module-vts).

## Features

- All 24 upstream `vhost_traffic_status*` directives and exact upstream defaults (`json` display format, `stats_by_upstream on`, implicit enable on `vhost_traffic_status_zone`).
- All 18 built-in `$vts_*` variables plus dynamic variables defined by `vhost_traffic_status_set_by_filter`.
- Exact wire-compatible JSON, JSONP, Prometheus (`/status/format/prometheus`), HTML (`/status/format/html`), and `/status/control` (`status`, `reset`, `delete`) endpoints.
- Lock-free shared-memory zone (CAS + seqlock, zero global mutex held by Goose code) with automatic dead-worker recovery on `SIGCHLD`.
- Versioned, CRC32-checked `vhost_traffic_status_dump` persistence across restarts.
- Zero C code; compiled directly into `naati` via `make ADD_MODULES=...`.

## Build

From a `naati` checkout:

```sh
make ADD_MODULES=/path/to/naati-mod-vts nginx
```

Verify the compiled-in module in `-V`:

```sh
build/sbin/nginx -V
```

Existing NGINX configs that include `load_module modules/ngx_http_vhost_traffic_status_module.so;` at the top level work out of the box when compiled with `ADD_MODULES=.../naati-mod-vts`.

## Configuration Example

```nginx
http {
    vhost_traffic_status_zone;

    server {
        listen 80;
        server_name example.com;

        location /status {
            vhost_traffic_status_display;
            vhost_traffic_status_display_format html;
        }
    }
}
```

Endpoints:
- `/status` (uses `vhost_traffic_status_display_format`, default `json`)
- `/status/format/json`
- `/status/format/jsonp`
- `/status/format/prometheus`
- `/status/format/html`
- `/status/control?cmd=status|reset|delete&group=*|server|filter|upstream@group|upstream@alone|cache&zone=...`

## Examples

- [examples/prometheus-grafana](examples/prometheus-grafana/): runnable Docker Compose stack that builds `naati` with `naati-mod-vts`, load-balances two upstream backends with disk caching and quotas, scrapes `/status/format/prometheus` with Prometheus, opens a pre-provisioned Grafana dashboard, and includes an end-to-end `./validate.sh` suite.

## License

Apache License 2.0. See [LICENSE](LICENSE).
