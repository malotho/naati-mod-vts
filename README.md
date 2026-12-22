# naati-mod-vts

Pure-Goose virtual host traffic status module for [naati](https://github.com/malotho/naati), targeting 1:1 drop-in compatibility with [vozlt/nginx-module-vts v0.2.7](https://github.com/vozlt/nginx-module-vts).

## Features

- All 24 upstream `vhost_traffic_status*` directives and exact upstream defaults (`json` display format, `stats_by_upstream on`, implicit enable on `vhost_traffic_status_zone`).
- All 18 built-in `$vts_*` variables plus dynamic variables defined by `vhost_traffic_status_set_by_filter`.
- Exact wire-compatible JSON, JSONP, Prometheus (`/status/format/prometheus`), HTML (`/status/format/html`), and `/status/control` (`status`, `reset`, `delete`) endpoints.
- Lock-free shared-memory zone (CAS + seqlock, zero global mutex held by Goose code) with automatic dead-worker recovery on `SIGCHLD`.
- Versioned, CRC32-checked `vhost_traffic_status_dump` persistence across restarts.
- Zero C code; compiled directly into `naati` via `make ADD_MODULES=...`.

## Quick Start (Prebuilt Multi-Arch Container Images)

Multi-arch (`linux/amd64`, `linux/arm64`) drop-in images with `naati-mod-vts` precompiled are published to GHCR on every release:

- Standard image (port `80` + internal metrics port `8081`):
  ```sh
  docker pull ghcr.io/malotho/naati-mod-vts:0.1.0
  ```
- Unprivileged image for Kubernetes / OpenShift (UID `101`, read-only rootfs ready, port `8080` + metrics port `8081`):
  ```sh
  docker pull ghcr.io/malotho/naati-mod-vts:0.1.0-unprivileged
  ```

Prebuilt Linux `amd64` and `arm64` tarballs with `SHA256SUMS` and SLSA provenance are also attached to [GitHub Releases](https://github.com/malotho/naati-mod-vts/releases).

## Build From Source (Custom `ADD_MODULES` Bundles)

If you combine `naati-mod-vts` with other Goose modules in your own CI pipeline, build from a pinned `naati` checkout:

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
    map $uri $route_group {
        default       other;
        ~^/api/items  api_items;
    }

    vhost_traffic_status_zone shared:vts:8m;
    vhost_traffic_status_filter_max_node 64 routes;

    server {
        listen 8080;
        server_name example.com;
        vhost_traffic_status_filter_by_set_key $route_group routes;

        location / {
            return 200 "ok\n";
        }
    }

    # Keep metrics on an internal-only port and block /status/control in production.
    server {
        listen 8081;
        access_log off;
        vhost_traffic_status_bypass_stats on;

        location ~* ^/status/control {
            deny all;
        }

        location /status {
            vhost_traffic_status_display;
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

- [examples/prometheus-grafana](examples/prometheus-grafana/): production-hardened non-root Docker Compose stack (`read_only: true`, `cap_drop: [ALL]`, `map`-normalized routes, locked `/status/control`, Prometheus alerting rules, pre-provisioned 10-panel Grafana dashboard, and end-to-end `./validate.sh`).
- [examples/kubernetes](examples/kubernetes/): Kubernetes `Deployment` (UID `101`, `readOnlyRootFilesystem: true`, `emptyDir` mounts, `/healthz` probes, `preStop` drain), `ConfigMap`, `Service`, Prometheus Operator `ServiceMonitor`, and `PrometheusRule`.

## License

Apache License 2.0. See [LICENSE](LICENSE).
