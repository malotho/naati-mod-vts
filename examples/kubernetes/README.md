# Kubernetes + Prometheus Operator Example

Production-shaped Kubernetes manifests for running the prebuilt non-root `ghcr.io/malotho/naati-mod-vts:0.1.0-unprivileged` image with Prometheus Operator `ServiceMonitor` scraping and `PrometheusRule` alerts.

## Highlights

- **Prebuilt immutable image:** uses `ghcr.io/malotho/naati-mod-vts:0.1.0-unprivileged` (no compilation in cluster).
- **Hardened Pod security:** `runAsNonRoot: true`, UID/GID `101`, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `seccompProfile: RuntimeDefault`, with `emptyDir` only for `/tmp` and `/var/cache/nginx`.
- **Stateless metrics:** omits `vhost_traffic_status_dump` so pods scale and roll cleanly while Prometheus `rate()` handles counter resets.
- **Cardinality control and locked control plane:** normalizes URLs via `map $uri $route_group` before `vhost_traffic_status_filter_by_set_key`, caps filter slots with `vhost_traffic_status_filter_max_node 64 routes;`, and blocks `/status/control` with HTTP `403`.
- **Zero-downtime rollouts:** readiness/liveness probes on `/healthz` (`bypass_stats on`) plus `preStop` drain sleep and `STOPSIGNAL SIGQUIT`.

## Deploy

With Prometheus Operator CRDs installed (`kube-prometheus-stack` or `prometheus-operator`):

```sh
kubectl apply -k examples/kubernetes/
```

If your `kube-prometheus-stack` installation filters `ServiceMonitor` and `PrometheusRule` objects by a release label (such as `release: kube-prometheus-stack`), add that label to [servicemonitor.yaml](servicemonitor.yaml) and [prometheusrule.yaml](prometheusrule.yaml).

Without Prometheus Operator CRDs, apply the core workload manifests directly:

```sh
kubectl apply \
  -f examples/kubernetes/namespace.yaml \
  -f examples/kubernetes/configmap.yaml \
  -f examples/kubernetes/deployment.yaml \
  -f examples/kubernetes/service.yaml
```

## Verify in Cluster

```sh
kubectl -n naati-vts rollout status deploy/naati-vts
kubectl -n naati-vts port-forward svc/naati-vts 8080:80 8081:8081
```

In another shell:

```sh
curl http://127.0.0.1:8080/api/items/42
curl http://127.0.0.1:8081/status/format/prometheus | grep nginx_vts_
curl -i http://127.0.0.1:8081/status/control?cmd=delete\&group=\*   # 403 Forbidden
```
