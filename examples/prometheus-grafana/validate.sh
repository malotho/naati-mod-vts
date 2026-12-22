#!/usr/bin/env bash
# Copyright 2026 The naati-mod-vts Authors
# SPDX-License-Identifier: Apache-2.0
# End-to-end validation for the naati-mod-vts Prometheus + Grafana example.
# Pure POSIX bash + curl + Perl 5 (zero Python).
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
cd "$SCRIPT_DIR"

NAATI_HTTP_PORT="${NAATI_HTTP_PORT:-8080}"
NAATI_STATUS_PORT="${NAATI_STATUS_PORT:-8081}"
PROMETHEUS_PORT="${PROMETHEUS_PORT:-9090}"
GRAFANA_PORT="${GRAFANA_PORT:-3000}"

DATA_URL="${NAATI_DATA_URL:-http://127.0.0.1:${NAATI_HTTP_PORT}}"
STATUS_URL="${NAATI_STATUS_URL:-http://127.0.0.1:${NAATI_STATUS_PORT}}"
PROM_URL="${PROM_URL:-http://127.0.0.1:${PROMETHEUS_PORT}}"
GRAFANA_URL="${GRAFANA_URL:-http://127.0.0.1:${GRAFANA_PORT}}"

wait_http() {
    local label="$1" url="$2" max_tries="${3:-45}"
    for i in $(seq 1 "$max_tries"); do
        if curl -fsS -o /dev/null "$url" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    echo "FAIL: timed out waiting for $label at $url" >&2
    return 1
}

echo "=== 1. Wait for naati, Prometheus, and Grafana ==="
wait_http "naati data plane" "$DATA_URL/healthz" 30
wait_http "naati status plane" "$STATUS_URL/status/format/json" 30
wait_http "Prometheus" "$PROM_URL/-/ready" 45
wait_http "Grafana" "$GRAFANA_URL/api/health" 45
echo "PASS all services ready"

echo "=== 2. Verify compiled module (-V) and drop-in load_module config test (-t) ==="
VOUT=$(docker compose exec -T naati naati -V 2>&1)
echo "$VOUT" | grep -q -- '--add-module=/mod-vts' || { echo "FAIL naati -V missing --add-module=/mod-vts: $VOUT" >&2; exit 1; }
docker compose exec -T naati nginx -t 2>&1 | grep -q 'test is successful' || { echo "FAIL nginx -t failed" >&2; exit 1; }
echo "PASS naati -V reports --add-module=/mod-vts and nginx -t accepts load_module"

echo "=== 3. Drive real traffic (multi-host, upstreams, cache, vars, quota, bypass) ==="
curl -fsS -H "Host: app.local" "$DATA_URL/" >/dev/null
SEEN_A=0
SEEN_B=0
for i in $(seq 1 6); do
    HDR=$(curl -fsSI -H "Host: app.local" "$DATA_URL/api/items")
    echo "$HDR" | grep -qi 'x-backend: backend-a' && SEEN_A=$((SEEN_A + 1))
    echo "$HDR" | grep -qi 'x-backend: backend-b' && SEEN_B=$((SEEN_B + 1))
done
[ "$SEEN_A" -ge 1 ] && [ "$SEEN_B" -ge 1 ] || { echo "FAIL weighted upstream did not hit both peers (a=$SEEN_A b=$SEEN_B)" >&2; exit 1; }

ERR_CODE=$(curl -sS -o /dev/null -w "%{http_code}" -H "Host: app.local" "$DATA_URL/api/error")
[ "$ERR_CODE" = "500" ] || { echo "FAIL /api/error expected 500 got $ERR_CODE" >&2; exit 1; }

NF_CODE=$(curl -sS -o /dev/null -w "%{http_code}" -H "Host: app.local" "$DATA_URL/notfound")
[ "$NF_CODE" = "404" ] || { echo "FAIL /notfound expected 404 got $NF_CODE" >&2; exit 1; }

curl -fsS -H "Host: app.local" "$DATA_URL/direct" >/dev/null

# Cache MISS then HIT (unique query string keeps re-runs idempotent)
CACHE_KEY="run-$$-$(date +%s)"
CACHE1=$(curl -fsSI -H "Host: app.local" "$DATA_URL/cached?k=${CACHE_KEY}")
CACHE2=$(curl -fsSI -H "Host: app.local" "$DATA_URL/cached?k=${CACHE_KEY}")
echo "$CACHE1" | grep -qi 'x-cache-status: MISS' || { echo "FAIL first /cached not MISS: $CACHE1" >&2; exit 1; }
echo "$CACHE2" | grep -qi 'x-cache-status: HIT' || { echo "FAIL second /cached not HIT: $CACHE2" >&2; exit 1; }

# Second virtual host
curl -fsS -H "Host: api.local" "$DATA_URL/api/orders" >/dev/null
curl -fsS -H "Host: api.local" "$DATA_URL/api/orders" >/dev/null

# $vts_* and set_by_filter variables
VARS_HDR=$(curl -fsSI -H "Host: app.local" "$DATA_URL/vars")
echo "$VARS_HDR" | grep -qiE '^x-vts-requests: [1-9][0-9]*' || { echo "FAIL missing X-Vts-Requests: $VARS_HDR" >&2; exit 1; }
echo "$VARS_HDR" | grep -qiE '^x-vts-filter-requests: [1-9][0-9]*' || { echo "FAIL missing X-Vts-Filter-Requests: $VARS_HDR" >&2; exit 1; }

# Traffic quota: reset quota.local first so re-runs stay idempotent, then send 8 requests
curl -fsS "$STATUS_URL/status/control?cmd=delete&group=server&zone=quota.local" >/dev/null
Q_OK=0
Q_429=0
for i in $(seq 1 8); do
    QC=$(curl -sS -o /dev/null -w "%{http_code}" -H "Host: quota.local" "$DATA_URL/quota")
    if [ "$QC" = "200" ]; then Q_OK=$((Q_OK + 1)); fi
    if [ "$QC" = "429" ]; then Q_429=$((Q_429 + 1)); fi
done
[ "$Q_OK" -ge 1 ] && [ "$Q_429" -ge 1 ] || { echo "FAIL /quota expected 200 then 429 (ok=$Q_OK 429=$Q_429)" >&2; exit 1; }

# Bypassed healthcheck must not create a serverZone entry
for i in $(seq 1 3); do
    curl -fsS -H "Host: bypass-check.local" "$DATA_URL/healthz" >/dev/null
done
echo "PASS traffic generation (backend-a=$SEEN_A, backend-b=$SEEN_B, cache MISS->HIT, vars, quota 429=$Q_429, healthz bypass)"

echo "=== 4. Verify HTML, JSON, JSONP, Prometheus, and /status/control endpoints ==="
HTML_CT=$(curl -fsSI "$STATUS_URL/status" | awk -F': ' 'tolower($1)=="content-type"{gsub(/\r/,"",$2); print $2}')
[ "$HTML_CT" = "text/html" ] || { echo "FAIL /status expected text/html got $HTML_CT" >&2; exit 1; }
HTML_BODY=$(curl -fsS "$STATUS_URL/status")
echo "$HTML_BODY" | grep -q 'nginx vhost traffic status monitor' || { echo "FAIL HTML dashboard title missing" >&2; exit 1; }
if echo "$HTML_BODY" | grep -q 'innerHTML'; then
    echo "FAIL HTML dashboard contains unsafe innerHTML" >&2; exit 1
fi

JSON_BODY=$(curl -fsS "$STATUS_URL/status/format/json")
printf '%s' "$JSON_BODY" | perl -MJSON::PP -e '
use strict; use warnings;
local $/; my $d = decode_json(<>);
die "moduleVersion mismatch: " . ($d->{moduleVersion} // "") if ($d->{moduleVersion} // "") ne "v0.2.7";
die "missing app.local" unless exists $d->{serverZones}{"app.local"};
die "missing api.local" unless exists $d->{serverZones}{"api.local"};
die "missing quota.local" unless exists $d->{serverZones}{"quota.local"};
die "bypass-check.local should not be recorded" if exists $d->{serverZones}{"bypass-check.local"};
my $app = $d->{serverZones}{"app.local"};
die "app.local 200 statusCode missing" if ($app->{statusCodes}{200} // 0) < 8;
die "app.local 404 statusCode missing" if ($app->{statusCodes}{404} // 0) < 1;
die "app.local 500 statusCode missing" if ($app->{statusCodes}{500} // 0) < 1;
die "app.local histogram buckets count != 8" if scalar(@{$app->{requestBuckets}{msecs} // []}) != 8;
die "quota.local 429 statusCode missing" if ($d->{serverZones}{"quota.local"}{statusCodes}{429} // 0) < 1;
die "filterZones.routes missing /api/items" unless exists $d->{filterZones}{routes}{"/api/items"};
die "filterZones.routes missing /cached" unless exists $d->{filterZones}{routes}{"/cached"};
my $pool = $d->{upstreamZones}{app_pool} // [];
die "upstreamZones.app_pool expected 2 backends, got " . scalar(@$pool) if scalar(@$pool) != 2;
for my $p (@$pool) {
    die "upstream peer $p->{server} had 0 requests" if ($p->{requestCounter} // 0) < 1;
}
my $ng = $d->{upstreamZones}{"::nogroups"} // [];
die "upstreamZones.::nogroups missing standalone backend" if scalar(@$ng) < 1;
my $cc = $d->{cacheZones}{app_cache} // {};
die "cacheZones.app_cache miss < 1" if ($cc->{responses}{miss} // 0) < 1;
die "cacheZones.app_cache hit < 1" if ($cc->{responses}{hit} // 0) < 1;
print "PASS JSON schema, serverZones, filterZones, upstreamZones, cacheZones, statusCodes, and histograms\n";
'

JSONP_BODY=$(curl -fsS "$STATUS_URL/status/format/jsonp")
printf '%s' "$JSONP_BODY" | grep -q '^vtsCallback({' || { echo "FAIL JSONP prefix mismatch" >&2; exit 1; }
printf '%s' "$JSONP_BODY" | grep -q '})$' || { echo "FAIL JSONP suffix mismatch" >&2; exit 1; }

PROM_BODY=$(curl -fsS "$STATUS_URL/status/format/prometheus")
printf '%s' "$PROM_BODY" | perl -MEncode -e '
use strict; use warnings;
local $/; my $raw = <>;
eval { Encode::decode("UTF-8", $raw, Encode::FB_CROAK | Encode::LEAVE_SRC) };
die "FAIL invalid UTF-8 in Prometheus output: $@" if $@;
for my $m (qw(
    nginx_vts_info
    nginx_vts_main_connections
    nginx_vts_main_shm_usage_bytes
    nginx_vts_server_requests_total
    nginx_vts_server_request_duration_seconds_bucket
    nginx_vts_status_code_requests_total
    nginx_vts_filter_requests_total
    nginx_vts_upstream_requests_total
    nginx_vts_cache_requests_total
)) {
    die "FAIL missing Prometheus metric $m" if index($raw, $m) < 0;
}
print "PASS Prometheus exposition UTF-8 and metric families\n";
'

# Control API: status -> reset -> delete on dedicated demo host
curl -fsS -H "Host: ctrl-demo.local" "$DATA_URL/" >/dev/null
curl -fsS -H "Host: ctrl-demo.local" "$DATA_URL/" >/dev/null
curl -fsS "$STATUS_URL/status/control?cmd=status&group=server&zone=ctrl-demo.local" | grep -q '"ctrl-demo.local"'
curl -fsS "$STATUS_URL/status/control?cmd=reset&group=server&zone=ctrl-demo.local" | grep -q '"processingReturn":true'
curl -fsS "$STATUS_URL/status/control?cmd=status&group=server&zone=ctrl-demo.local" | grep -q '"requestCounter":0'
curl -fsS "$STATUS_URL/status/control?cmd=delete&group=server&zone=ctrl-demo.local" | grep -q '"processingReturn":true'
CTRL_AFTER=$(curl -fsS "$STATUS_URL/status/control?cmd=status&group=server&zone=ctrl-demo.local")
[ "$CTRL_AFTER" = "{}" ] || { echo "FAIL /status/control delete left: $CTRL_AFTER" >&2; exit 1; }
echo "PASS HTML, JSONP, and /status/control (status, reset, delete)"

echo "=== 5. Verify live Prometheus scrape target and PromQL queries ==="
prom_check() {
    local expr="$1" min_val="$2" min_series="${3:-1}"
    local resp
    resp=$(curl -fsS --get --data-urlencode "query=${expr}" "$PROM_URL/api/v1/query")
    printf '%s' "$resp" | perl -MJSON::PP -e '
        use strict; use warnings;
        my ($expr, $min_val, $min_series) = @ARGV;
        local $/; my $d = decode_json(<STDIN>);
        die "PromQL query status != success for $expr" if ($d->{status} // "") ne "success";
        my $res = $d->{data}{result} // [];
        die "PromQL $expr returned " . scalar(@$res) . " series (expected >= $min_series)" if scalar(@$res) < $min_series;
        my $ok = 0;
        for my $r (@$res) {
            my $v = $r->{value}[1] + 0;
            $ok++ if $v >= $min_val;
        }
        die "PromQL $expr had only $ok series >= $min_val (expected >= $min_series)" if $ok < $min_series;
    ' "$expr" "$min_val" "$min_series"
}

SCRAPED=0
for i in $(seq 1 25); do
    TARGETS=$(curl -fsS "$PROM_URL/api/v1/targets")
    if printf '%s' "$TARGETS" | perl -MJSON::PP -e '
        local $/; my $d = decode_json(<STDIN>);
        for my $t (@{$d->{data}{activeTargets} // []}) {
            if (($t->{labels}{job} // "") eq "naati_vts" && ($t->{health} // "") eq "up" && ($t->{lastError} // "") eq "") {
                exit 0;
            }
        }
        exit 1;
    ' && prom_check 'nginx_vts_status_code_requests_total{host="quota.local",code="429"}' 1 1 2>/dev/null; then
        SCRAPED=1
        break
    fi
    sleep 1
done
[ "$SCRAPED" = "1" ] || { echo "FAIL Prometheus target naati_vts did not scrape post-traffic metrics cleanly" >&2; curl -sS "$PROM_URL/api/v1/targets" >&2; exit 1; }

prom_check 'nginx_vts_info{module_version="v0.2.7"}' 1 1
prom_check 'nginx_vts_server_requests_total{host="app.local",code="2xx"}' 8 1
prom_check 'nginx_vts_status_code_requests_total{host="quota.local",code="429"}' 1 1
prom_check 'nginx_vts_filter_requests_total{filter="routes",filter_name="/api/items",code="2xx"}' 6 1
prom_check 'nginx_vts_upstream_requests_total{upstream="app_pool",code="2xx"}' 1 2
prom_check 'nginx_vts_cache_requests_total{cache_zone="app_cache",status="hit"}' 1 1
prom_check 'nginx_vts_server_request_duration_seconds_count{host="app.local"}' 10 1
echo "PASS Prometheus scrape UP (zero parse errors) and all 7 PromQL assertions passed"

echo "=== 6. Verify Grafana health, provisioned dashboard, and live PromQL proxy ==="
curl -fsS "$GRAFANA_URL/api/health" | grep -q '"database": *"ok"'
curl -fsS "$GRAFANA_URL/api/dashboards/uid/naati-mod-vts" | perl -MJSON::PP -e '
    local $/; my $d = decode_json(<>);
    my $n = scalar(@{$d->{dashboard}{panels} // []});
    die "Grafana dashboard missing panels ($n)" if $n < 10;
    print "PASS Grafana dashboard naati-mod-vts loaded ($n panels)\n";
'
DS_RESP=$(curl -fsS -X POST "$GRAFANA_URL/api/ds/query" \
    -H 'Content-Type: application/json' \
    -d '{"queries":[{"refId":"A","datasource":{"type":"prometheus","uid":"prometheus"},"expr":"sum(nginx_vts_server_requests_total{host=\"app.local\"})","instant":true}],"from":"now-5m","to":"now"}')
printf '%s' "$DS_RESP" | perl -MJSON::PP -e '
    local $/; my $d = decode_json(<STDIN>);
    my $frames = $d->{results}{A}{frames} // [];
    die "Grafana /api/ds/query returned no frames" if scalar(@$frames) < 1;
    my $vals = $frames->[0]{data}{values}[1] // [];
    die "Grafana /api/ds/query value <= 0" if !@$vals || ($vals->[0] + 0) <= 0;
    print "PASS Grafana -> Prometheus -> naati-mod-vts live query returned app.local requests=" . $vals->[0] . "\n";
'
perl -MJSON::PP -e '
    use strict; use warnings;
    my ($url, $file) = @ARGV;
    open my $fh, "<", $file or die $!;
    local $/; my $dash = decode_json(<$fh>); close $fh;
    my $ok = 0;
    for my $p (@{$dash->{panels}}) {
        for my $t (@{$p->{targets}}) {
            my $payload = encode_json({
                queries => [{
                    refId => $t->{refId},
                    datasource => $p->{datasource},
                    expr => $t->{expr},
                    range => JSON::PP::true,
                    intervalMs => 5000,
                    maxDataPoints => 100
                }],
                from => "now-15m",
                to => "now"
            });
            open my $cf, "-|", "curl", "-fsS", "-X", "POST", "$url/api/ds/query", "-H", "Content-Type: application/json", "-d", $payload or die $!;
            my $resp = do { local $/; <$cf> }; close $cf;
            my $r = decode_json($resp);
            my $entry = $r->{results}{$t->{refId}};
            die "Grafana panel $p->{id} ($p->{title}) error: " . ($entry->{error} // "missing") if !$entry || $entry->{error};
            $ok++;
        }
    }
    print "PASS all $ok Grafana dashboard panel PromQL queries executed cleanly\n";
' "$GRAFANA_URL" "$SCRIPT_DIR/grafana/provisioning/dashboards/json/naati-vts.json"

echo "=== 7. Verify vhost_traffic_status_dump persistence across container restart ==="
sleep 2.5
docker compose exec -T naati test -s /var/lib/naati-vts/vts.db || { echo "FAIL /var/lib/naati-vts/vts.db missing or empty" >&2; exit 1; }
BEFORE_CNT=$(curl -fsS "$STATUS_URL/status/control?cmd=status&group=server&zone=app.local" | perl -MJSON::PP -e 'local $/; my $d = decode_json(<>); print $d->{"app.local"}{requestCounter} // 0;')
docker compose restart naati >/dev/null
wait_http "naati after restart" "$STATUS_URL/status/format/json" 30
AFTER_CNT=$(curl -fsS "$STATUS_URL/status/control?cmd=status&group=server&zone=app.local" | perl -MJSON::PP -e 'local $/; my $d = decode_json(<>); print $d->{"app.local"}{requestCounter} // 0;')
[ "$AFTER_CNT" -ge "$BEFORE_CNT" ] || { echo "FAIL counter lost on restart (before=$BEFORE_CNT after=$AFTER_CNT)" >&2; exit 1; }
curl -fsS -H "Host: app.local" "$DATA_URL/" >/dev/null
NEXT_CNT=$(curl -fsS "$STATUS_URL/status/control?cmd=status&group=server&zone=app.local" | perl -MJSON::PP -e 'local $/; my $d = decode_json(<>); print $d->{"app.local"}{requestCounter} // 0;')
[ "$NEXT_CNT" -gt "$AFTER_CNT" ] || { echo "FAIL counter did not advance after restart ($AFTER_CNT -> $NEXT_CNT)" >&2; exit 1; }
echo "PASS vts.db dump persistence across restart ($BEFORE_CNT -> $AFTER_CNT -> $NEXT_CNT)"

echo "ALL END-TO-END EXAMPLE CHECKS PASSED"
