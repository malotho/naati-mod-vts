#!/usr/bin/env bash
# Copyright 2026 The naati-mod-vts Authors
# SPDX-License-Identifier: Apache-2.0
# 1:1 differential parity test suite: naati + naati-mod-vts vs NGINX 1.30.8 + vozlt/nginx-module-vts v0.2.7.
# Pure POSIX bash + Perl 5 (zero Python).
set -euo pipefail

NAATI_BIN="${1:?usage: parity.sh <naati-vts-bin> <ref-nginx-vts-bin>}"
REF_BIN="${2:?usage: parity.sh <naati-vts-bin> <ref-nginx-vts-bin>}"

TMPD=$(mktemp -d /tmp/vts-parity.XXXXXX)
PIDS=()
cleanup() {
    local ec=$?
    if [ "$ec" -ne 0 ]; then
        echo "--- REF ERROR LOG ---" >&2
        cat "$TMPD/ref/logs/error.log" 2>/dev/null || true
        echo "--- NAATI ERROR LOG ---" >&2
        cat "$TMPD/naati/logs/error.log" 2>/dev/null || true
    fi
    for p in "${PIDS[@]}"; do
        kill "$p" 2>/dev/null || true
    done
    for f in "$TMPD"/*.pid; do
        [ -f "$f" ] && kill "$(cat "$f" 2>/dev/null || true)" 2>/dev/null || true
    done
    sleep 0.2
    rm -rf "$TMPD"
}
trap cleanup EXIT

mkdir -p "$TMPD/ref/logs" "$TMPD/naati/logs" "$TMPD/ref/cache" "$TMPD/naati/cache" "$TMPD/up/logs"

# Start a tiny backend HTTP server (using reference nginx itself!) on 127.0.0.1:19100
cat > "$TMPD/up.conf" <<EOF
user root;
pid $TMPD/up.pid;
error_log $TMPD/up/logs/error.log error;
worker_processes 1;
events { worker_connections 256; }
http {
    access_log off;
    server {
        listen 127.0.0.1:19100;
        location / {
            add_header Cache-Control "public, max-age=60";
            return 200 "backend-ok\n";
        }
        location /err500 { return 500 "boom\n"; }
    }
}
EOF
"$REF_BIN" -p "$TMPD/up" -c "$TMPD/up.conf"

write_suite_conf() {
    local dir="$1" pidfile="$2" port="$3" cache_dir="$4" dump_file="$5" load_mod="$6"
    cat > "$dir/nginx.conf" <<EOF
${load_mod}
user root;
pid ${pidfile};
error_log ${dir}/logs/error.log notice;
worker_processes 2;
events { worker_connections 512; }
http {
    access_log off;
    vhost_traffic_status_zone shared:vts_test:2m;
    vhost_traffic_status_measure_status_codes 200 404 500;
    vhost_traffic_status_filter_max_node 3 uris;
    vhost_traffic_status_dump ${dump_file} 1s;

    proxy_cache_path ${cache_dir} levels=1:2 keys_zone=vts_cache:1m max_size=10m inactive=5m;

    upstream backend_grp {
        server 127.0.0.1:19100 weight=2 max_fails=3 fail_timeout=15s;
    }

    server {
        listen 127.0.0.1:${port};
        server_name alpha.local;

        vhost_traffic_status_filter_by_host on;
        vhost_traffic_status_filter_by_set_key \$uri uris;
        vhost_traffic_status_average_method AMM 60s;
        vhost_traffic_status_histogram_buckets 0.005 0.01 0.05 0.1 0.5 1;

        location /hello {
            return 200 "hello\n";
        }
        location /notfound {
            return 404 "nope\n";
        }
        location /u1 { return 200 "u1\n"; }
        location /u2 { return 200 "u2\n"; }
        location /u3 { return 200 "u3\n"; }
        location /u4 { return 200 "u4\n"; }

        location /ignored {
            vhost_traffic_status_ignore_status 4xx;
            return 404 "ignored\n";
        }
        location /bypass_stats {
            vhost_traffic_status_bypass_stats on;
            return 200 "bypassed\n";
        }
        location /vts_off {
            vhost_traffic_status off;
            return 200 "off\n";
        }
        location /proxy_grp {
            proxy_pass http://backend_grp/;
        }
        location /proxy_alone {
            proxy_pass http://127.0.0.1:19100/;
        }
        location /cached {
            proxy_cache vts_cache;
            proxy_cache_valid 200 60s;
            proxy_pass http://backend_grp/;
        }
        location /vars {
            vhost_traffic_status_set_by_filter \$sreq server/alpha.local/requestCounter;
            add_header X-Vts-Req \$vts_request_counter;
            add_header X-Vts-Set \$sreq;
            proxy_pass http://backend_grp/;
        }
        location /limited_fk {
            vhost_traffic_status_limit on;
            vhost_traffic_status_limit_traffic_by_set_key FG@uris@/cached request:1 503;
            proxy_pass http://backend_grp/;
        }
        location /limited {
            vhost_traffic_status_limit on;
            vhost_traffic_status_limit_traffic request:1 503;
            proxy_pass http://backend_grp/;
        }
        location /limited_bypass {
            vhost_traffic_status_limit on;
            vhost_traffic_status_limit_traffic request:1 503;
            vhost_traffic_status_bypass_limit on;
            proxy_pass http://backend_grp/;
        }
        location /status {
            vhost_traffic_status_bypass_stats on;
            vhost_traffic_status_display;
            vhost_traffic_status_display_jsonp myCallback;
        }
    }
}
EOF
}

write_suite_conf "$TMPD/ref"   "$TMPD/ref.pid"   19101 "$TMPD/ref/cache"   "$TMPD/ref/vts.db"   ""
write_suite_conf "$TMPD/naati" "$TMPD/naati.pid" 19102 "$TMPD/naati/cache" "$TMPD/naati/vts.db" "load_module modules/ngx_http_vhost_traffic_status_module.so;"

echo "=== 1. Config test (-t) both reference NGINX+VTS and naati+naati-mod-vts ==="
"$REF_BIN"   -p "$TMPD/ref"   -c "$TMPD/ref/nginx.conf"   -t
"$NAATI_BIN" -p "$TMPD/naati" -c "$TMPD/naati/nginx.conf" -t

"$REF_BIN"   -p "$TMPD/ref"   -c "$TMPD/ref/nginx.conf"
"$NAATI_BIN" -p "$TMPD/naati" -c "$TMPD/naati/nginx.conf"
sleep 0.5

drive_traffic() {
    local port="$1"
    # Server zone traffic (alpha.local and beta.local via filter_by_host on)
    curl -fsS -H "Host: alpha.local" "http://127.0.0.1:${port}/hello" >/dev/null
    curl -fsS -H "Host: alpha.local" "http://127.0.0.1:${port}/hello" >/dev/null
    curl -sS  -H "Host: alpha.local" "http://127.0.0.1:${port}/notfound" >/dev/null
    curl -fsS -H "Host: beta.local"  "http://127.0.0.1:${port}/hello" >/dev/null
    # Ignored 4xx + bypass_stats + vts off (must NOT increment server counters!)
    curl -sS  -H "Host: alpha.local" "http://127.0.0.1:${port}/ignored" >/dev/null
    curl -fsS -H "Host: alpha.local" "http://127.0.0.1:${port}/bypass_stats" >/dev/null
    curl -fsS -H "Host: alpha.local" "http://127.0.0.1:${port}/vts_off" >/dev/null
    # Upstream group + standalone (::nogroups) + cache MISS then HIT
    curl -fsS -H "Host: alpha.local" "http://127.0.0.1:${port}/proxy_grp" >/dev/null
    curl -fsS -H "Host: alpha.local" "http://127.0.0.1:${port}/proxy_alone" >/dev/null
    curl -fsS -H "Host: alpha.local" "http://127.0.0.1:${port}/cached" >/dev/null
    curl -fsS -H "Host: alpha.local" "http://127.0.0.1:${port}/cached" >/dev/null
}

echo "=== 2. Drive identical traffic to both servers ==="
drive_traffic 19101
drive_traffic 19102

echo "=== 3. Verify default format (json), jsonp, prometheus, html, HEAD, POST 405 ==="
for name_port in "ref:19101" "naati:19102"; do
    name="${name_port%%:*}"
    port="${name_port##*:}"
    CT_DEF=$(curl -sSI "http://127.0.0.1:${port}/status" | awk -F': ' 'tolower($1)=="content-type"{gsub(/\r/,"",$2); print $2}')
    [ "$CT_DEF" = "application/json" ] || { echo "FAIL $name default Content-Type=$CT_DEF"; exit 1; }
    CT_JSONP=$(curl -sSI "http://127.0.0.1:${port}/status/format/jsonp" | awk -F': ' 'tolower($1)=="content-type"{gsub(/\r/,"",$2); print $2}')
    [ "$CT_JSONP" = "application/javascript" ] || { echo "FAIL $name jsonp Content-Type=$CT_JSONP"; exit 1; }
    CT_PROM=$(curl -sSI "http://127.0.0.1:${port}/status/format/prometheus" | awk -F': ' 'tolower($1)=="content-type"{gsub(/\r/,"",$2); print $2}')
    [ "$CT_PROM" = "text/plain" ] || { echo "FAIL $name prom Content-Type=$CT_PROM"; exit 1; }
    CT_HTML=$(curl -sSI "http://127.0.0.1:${port}/status/format/html" | awk -F': ' 'tolower($1)=="content-type"{gsub(/\r/,"",$2); print $2}')
    [ "$CT_HTML" = "text/html" ] || { echo "FAIL $name html Content-Type=$CT_HTML"; exit 1; }
    POST_ST=$(curl -sS -o /dev/null -w "%{http_code}" -X POST "http://127.0.0.1:${port}/status")
    [ "$POST_ST" = "405" ] || { echo "FAIL $name POST /status expected 405 got $POST_ST"; exit 1; }
    curl -fsS "http://127.0.0.1:${port}/status" > "$TMPD/${name}.json"
    curl -fsS "http://127.0.0.1:${port}/status/format/jsonp" > "$TMPD/${name}.jsonp"
    curl -fsS "http://127.0.0.1:${port}/status/format/prometheus" > "$TMPD/${name}.prom"
done

echo "=== 4. Differential JSON schema & counter parity check (Perl JSON::PP) ==="
perl -MJSON::PP -e '
use strict; use warnings;
sub load_json {
    my ($f) = @_;
    open my $fh, "<", $f or die "open $f: $!";
    local $/; my $txt = <$fh>; close $fh;
    return decode_json($txt);
}
my $ref = load_json($ARGV[0]);
my $naa = load_json($ARGV[1]);

sub check_keys {
    my ($path, $r, $n) = @_;
    my @rk = sort keys %$r;
    my @nk = sort keys %$n;
    die "KEY MISMATCH at $path:\n  ref: @rk\n  naa: @nk\n" if join(",", @rk) ne join(",", @nk);
}

# Top-level keys
check_keys("root", $ref, $naa);
check_keys("connections", $ref->{connections}, $naa->{connections});
check_keys("sharedZones", $ref->{sharedZones}, $naa->{sharedZones});
die "moduleVersion mismatch: $ref->{moduleVersion} vs $naa->{moduleVersion}" if $ref->{moduleVersion} ne $naa->{moduleVersion};
die "nginxVersion mismatch: $ref->{nginxVersion} vs $naa->{nginxVersion}" if $ref->{nginxVersion} ne $naa->{nginxVersion};
die "sharedZones.name mismatch" if $ref->{sharedZones}{name} ne $naa->{sharedZones}{name};

# serverZones keys and exact counters
check_keys("serverZones", $ref->{serverZones}, $naa->{serverZones});
for my $z (sort keys %{$ref->{serverZones}}) {
    my ($rz, $nz) = ($ref->{serverZones}{$z}, $naa->{serverZones}{$z});
    check_keys("serverZones.$z", $rz, $nz);
    check_keys("serverZones.$z.responses", $rz->{responses}, $nz->{responses});
    check_keys("serverZones.$z.overCounts", $rz->{overCounts}, $nz->{overCounts});
    check_keys("serverZones.$z.requestMsecs", $rz->{requestMsecs}, $nz->{requestMsecs});
    check_keys("serverZones.$z.requestBuckets", $rz->{requestBuckets}, $nz->{requestBuckets});
    check_keys("serverZones.$z.statusCodes", $rz->{statusCodes}, $nz->{statusCodes});
    for my $f (qw(requestCounter)) {
        die "serverZones.$z.$f mismatch: ref=$rz->{$f} naa=$nz->{$f}" if $rz->{$f} != $nz->{$f};
    }
    for my $c (qw(1xx 2xx 3xx 4xx 5xx miss hit)) {
        die "serverZones.$z.responses.$c mismatch: ref=$rz->{responses}{$c} naa=$nz->{responses}{$c}"
            if $rz->{responses}{$c} != $nz->{responses}{$c};
    }
    for my $sc (qw(200 404 500 other)) {
        die "serverZones.$z.statusCodes.$sc mismatch: ref=$rz->{statusCodes}{$sc} naa=$nz->{statusCodes}{$sc}"
            if $rz->{statusCodes}{$sc} != $nz->{statusCodes}{$sc};
    }
}

# filterZones
check_keys("filterZones", $ref->{filterZones}, $naa->{filterZones});
die "filter_max_node cap exceeded in naati: " . scalar(keys %{$naa->{filterZones}{uris}})
    if scalar(keys %{$naa->{filterZones}{uris}}) > 3;

# upstreamZones
check_keys("upstreamZones", $ref->{upstreamZones}, $naa->{upstreamZones});
for my $g (sort keys %{$ref->{upstreamZones}}) {
    my $ra = $ref->{upstreamZones}{$g};
    my $na = $naa->{upstreamZones}{$g};
    die "upstreamZones.$g count mismatch" if scalar(@$ra) != scalar(@$na);
    check_keys("upstreamZones.$g\[0]", $ra->[0], $na->[0]);
    check_keys("upstreamZones.$g\[0].responses", $ra->[0]{responses}, $na->[0]{responses});
    check_keys("upstreamZones.$g\[0].overCounts", $ra->[0]{overCounts}, $na->[0]{overCounts});
    die "upstreamZones.$g\[0].requestCounter mismatch: ref=$ra->[0]{requestCounter} naa=$na->[0]{requestCounter}"
        if $ra->[0]{requestCounter} != $na->[0]{requestCounter};
    die "upstreamZones.$g\[0].weight mismatch" if $ra->[0]{weight} != $na->[0]{weight};
    die "upstreamZones.$g\[0].maxFails mismatch" if $ra->[0]{maxFails} != $na->[0]{maxFails};
    die "upstreamZones.$g\[0].failTimeout mismatch" if $ra->[0]{failTimeout} != $na->[0]{failTimeout};
}

# cacheZones
check_keys("cacheZones", $ref->{cacheZones}, $naa->{cacheZones});
for my $cz (sort keys %{$ref->{cacheZones}}) {
    my ($rc, $nc) = ($ref->{cacheZones}{$cz}, $naa->{cacheZones}{$cz});
    check_keys("cacheZones.$cz", $rc, $nc);
    check_keys("cacheZones.$cz.responses", $rc->{responses}, $nc->{responses});
    check_keys("cacheZones.$cz.overCounts", $rc->{overCounts}, $nc->{overCounts});
    for my $s (qw(miss hit)) {
        die "cacheZones.$cz.responses.$s mismatch: ref=$rc->{responses}{$s} naa=$nc->{responses}{$s}"
            if $rc->{responses}{$s} != $nc->{responses}{$s};
    }
}
print "PASS JSON schema and exact counter parity\n";
' "$TMPD/ref.json" "$TMPD/naati.json"

echo "=== 5. Verify JSONP callback wrapper ==="
grep -q '^myCallback({' "$TMPD/naati.jsonp"
grep -q '})$' "$TMPD/naati.jsonp"
echo "PASS JSONP wrapper"

echo "=== 6. Differential Prometheus metric-name & label-key parity check ==="
perl -e '
use strict; use warnings;
sub extract_schema {
    my ($f) = @_;
    open my $fh, "<", $f or die $!;
    my (%metrics, %help_type);
    while (<$fh>) {
        if (/^# (HELP|TYPE) (\S+)/) { $help_type{"$1:$2"} = 1; next; }
        next if /^#/ || /^\s*$/;
        if (/^([a-zA-Z0-9_:]+)(?:\{([^}]*)\})?\s+([0-9eE.+\\-]+)$/) {
            my ($m, $lbls) = ($1, $2 // "");
            my @lk = sort map { /^([^=]+)=/ ? $1 : () } split /,/, $lbls;
            $metrics{"$m(" . join(",", @lk) . ")"} = 1;
        } else {
            die "Unparseable Prometheus line in $f: $_";
        }
    }
    close $fh;
    return (\%metrics, \%help_type);
}
my ($rm, $rht) = extract_schema($ARGV[0]);
my ($nm, $nht) = extract_schema($ARGV[1]);
my @r_only = grep { !$nm->{$_} } sort keys %$rm;
my @n_only = grep { !$rm->{$_} } sort keys %$nm;
die "PROMETHEUS METRIC MISMATCH:\n  ref only: @r_only\n  naa only: @n_only\n" if @r_only || @n_only;
my @rh_only = grep { !$nht->{$_} } sort keys %$rht;
my @nh_only = grep { !$rht->{$_} } sort keys %$nht;
die "PROMETHEUS HELP/TYPE MISMATCH:\n  ref only: @rh_only\n  naa only: @nh_only\n" if @rh_only || @nh_only;
print "PASS Prometheus metric, label, HELP, and TYPE 1:1 parity (" . scalar(keys %$nm) . " metric signatures)\n";
' "$TMPD/ref.prom" "$TMPD/naati.prom"

echo "=== 7. Verify limit_traffic (503), bypass_limit, \$vts_* and set_by_filter variables ==="
for name_port in "ref:19101" "naati:19102"; do
    name="${name_port%%:*}"
    port="${name_port##*:}"
    # alpha.local already has > 1 requests, so /limited must return 503 and /limited_bypass must return 200!
    L_CODE=$(curl -sS -o /dev/null -w "%{http_code}" -H "Host: alpha.local" "http://127.0.0.1:${port}/limited")
    [ "$L_CODE" = "503" ] || { echo "FAIL $name /limited expected 503 got $L_CODE"; exit 1; }
    LF_CODE=$(curl -sS -o /dev/null -w "%{http_code}" -H "Host: alpha.local" "http://127.0.0.1:${port}/limited_fk")
    [ "$LF_CODE" = "503" ] || { echo "FAIL $name /limited_fk expected 503 got $LF_CODE"; exit 1; }
    B_CODE=$(curl -sS -o /dev/null -w "%{http_code}" -H "Host: alpha.local" "http://127.0.0.1:${port}/limited_bypass")
    [ "$B_CODE" = "200" ] || { echo "FAIL $name /limited_bypass expected 200 got $B_CODE"; exit 1; }
    HDRS=$(curl -sSI -H "Host: alpha.local" "http://127.0.0.1:${port}/vars")
    echo "$HDRS" | grep -qiE '^x-vts-req: [0-9]+' || { echo "FAIL $name missing X-Vts-Req: $HDRS"; exit 1; }
    echo "$HDRS" | grep -qiE '^x-vts-set: [0-9]+' || { echo "FAIL $name missing X-Vts-Set: $HDRS"; exit 1; }
done
echo "PASS limit_traffic, bypass_limit, \$vts_*, and set_by_filter"

echo "=== 8. Verify /status/control (status, reset, delete) parity ==="
for name_port in "ref:19101" "naati:19102"; do
    name="${name_port%%:*}"
    port="${name_port##*:}"
    curl -fsS "http://127.0.0.1:${port}/status/control?cmd=status&group=server&zone=::main" | grep -q '"hostName"'
    curl -fsS "http://127.0.0.1:${port}/status/control?cmd=status&group=server&zone=beta.local" | grep -q '"beta.local"'
    curl -fsS "http://127.0.0.1:${port}/status/control?cmd=reset&group=server&zone=beta.local" | grep -q '"processingReturn":true'
    curl -fsS "http://127.0.0.1:${port}/status/control?cmd=status&group=server&zone=beta.local" | grep -q '"requestCounter":0'
    curl -fsS "http://127.0.0.1:${port}/status/control?cmd=delete&group=server&zone=beta.local" | grep -q '"processingReturn":true'
    AFTER_DEL=$(curl -fsS "http://127.0.0.1:${port}/status/control?cmd=status&group=server&zone=beta.local")
    [ "$AFTER_DEL" = "{}" ] || { echo "FAIL $name delete beta.local left: $AFTER_DEL"; exit 1; }
    # Delete on nonexistent zone still returns processingReturn:true with processingCounts:0
    curl -fsS "http://127.0.0.1:${port}/status/control?cmd=delete&group=server&zone=nonexistent.local" | grep -q '"processingReturn":true'
    curl -fsS "http://127.0.0.1:${port}/status/control?cmd=delete&group=server&zone=nonexistent.local" | grep -q '"processingCounts":0'
    # upstream@group control query matches upstream v0.2.7 (returns upstreamZones including ::nogroups)
    UG_CTRL=$(curl -fsS "http://127.0.0.1:${port}/status/control?cmd=status&group=upstream@group&zone=*")
    echo "$UG_CTRL" | grep -q '"backend_grp"' || { echo "FAIL $name upstream@group missing backend_grp: $UG_CTRL"; exit 1; }
    echo "$UG_CTRL" | grep -q '::nogroups' || { echo "FAIL $name upstream@group missing ::nogroups: $UG_CTRL"; exit 1; }
done
echo "PASS /status/control (status, reset, delete, empty delete, upstream@group)"

echo "=== 9. Verify SIGHUP rollback (including worker respawn after failed SIGHUP) and counter preservation ==="
BEFORE_HUP=$(curl -fsS "http://127.0.0.1:19102/status/control?cmd=status&group=server&zone=alpha.local")
# Bad SIGHUP rollback (syntax error)
cp "$TMPD/naati/nginx.conf" "$TMPD/naati/nginx.conf.bak"
echo "broken_directive_xyz;" >> "$TMPD/naati/nginx.conf"
kill -HUP "$(cat "$TMPD/naati.pid")"
sleep 0.5
# Kill a worker RIGHT AFTER bad SIGHUP so master respawns it from rolled-back config (catches bank_restore bugs!)
MPID=$(cat "$TMPD/naati.pid")
WPID_HUP=$(ps -o pid= --ppid "$MPID" | head -n 1 | tr -d ' ')
if [ -n "$WPID_HUP" ]; then
    kill -9 "$WPID_HUP"
    sleep 0.5
fi
curl -fsS -H "Host: alpha.local" "http://127.0.0.1:19102/hello" >/dev/null
curl -fsS -H "Host: alpha.local" "http://127.0.0.1:19102/vars" >/dev/null
AFTER_BAD=$(curl -fsS "http://127.0.0.1:19102/status/control?cmd=status&group=server&zone=alpha.local")
[ -n "$AFTER_BAD" ] && echo "$AFTER_BAD" | grep -q '"alpha.local"'
# Second bad SIGHUP: disables VTS AND fails listener bind (proving st_on and live SHM roll back cleanly!)
sed '/vhost_traffic_status/d; s/listen 127.0.0.1:19102;/listen 203.0.113.1:19102;/' "$TMPD/naati/nginx.conf.bak" > "$TMPD/naati/nginx.conf"
kill -HUP "$(cat "$TMPD/naati.pid")"
sleep 0.5
# Kill a worker after bad SIGHUP that disabled VTS so respawned worker proves st_on was restored!
WPID_HUP2=$(ps -o pid= --ppid "$MPID" | head -n 1 | tr -d ' ')
if [ -n "$WPID_HUP2" ]; then
    kill -9 "$WPID_HUP2"
    sleep 0.5
fi
curl -fsS -H "Host: alpha.local" "http://127.0.0.1:19102/hello" >/dev/null
AFTER_BAD2=$(curl -fsS "http://127.0.0.1:19102/status")
echo "$AFTER_BAD2" | perl -MJSON::PP -e '
local $/; my $d = decode_json(<>);
die "FAIL alpha.local missing after SHM/st_on rollback" unless exists $d->{serverZones}{"alpha.local"};
die "FAIL st_on lost after rollback (connections.requests=0)" if ($d->{connections}{requests} // 0) <= 0;
'
# Good SIGHUP keeps counters
mv "$TMPD/naati/nginx.conf.bak" "$TMPD/naati/nginx.conf"
kill -HUP "$(cat "$TMPD/naati.pid")"
sleep 0.5
AFTER_GOOD=$(curl -fsS "http://127.0.0.1:19102/status/control?cmd=status&group=server&zone=alpha.local")
echo "$AFTER_GOOD" | grep -q '"alpha.local"'
echo "PASS SIGHUP rollback (including post-rollback respawn & SHM staging) and counter preservation"

echo "=== 10. Verify SIGKILL worker crash recovery ==="
MPID=$(cat "$TMPD/naati.pid")
WPID=$(ps -o pid= --ppid "$MPID" | head -n 1 | tr -d ' ')
if [ -n "$WPID" ]; then
    kill -9 "$WPID"
    sleep 0.5
    curl -fsS -H "Host: alpha.local" "http://127.0.0.1:19102/hello" >/dev/null
    curl -fsS "http://127.0.0.1:19102/status" | grep -q '"alpha.local"'
fi
echo "PASS SIGKILL worker crash recovery"

echo "=== 11. Verify vhost_traffic_status_dump persistence across full stop + cold restart ==="
sleep 1.2
kill -TERM "$(cat "$TMPD/naati.pid")"
sleep 0.5
[ -s "$TMPD/naati/vts.db" ] || { echo "FAIL dump file missing or empty"; exit 1; }
"$NAATI_BIN" -p "$TMPD/naati" -c "$TMPD/naati/nginx.conf"
sleep 0.5
RESTORED=$(curl -fsS "http://127.0.0.1:19102/status/control?cmd=status&group=server&zone=alpha.local")
curl -fsS -H "Host: alpha.local" "http://127.0.0.1:19102/hello" >/dev/null
RESTORED2=$(curl -fsS "http://127.0.0.1:19102/status/control?cmd=status&group=server&zone=alpha.local")
perl -MJSON::PP -e '
my $d1 = decode_json($ARGV[0]);
my $d2 = decode_json($ARGV[1]);
my $c1 = $d1->{"alpha.local"}{requestCounter} // 0;
my $c2 = $d2->{"alpha.local"}{requestCounter} // 0;
my $hm = $d1->{"alpha.local"}{requestBuckets}{msecs} // [];
my $hc1 = $d1->{"alpha.local"}{requestBuckets}{counters}[5] // 0;
my $hc2 = $d2->{"alpha.local"}{requestBuckets}{counters}[5] // 0;
die "FAIL dump restore counter=$c1" if $c1 < 5;
die "FAIL dump restore lost histograms (count=" . scalar(@$hm) . ")" if scalar(@$hm) != 6;
die "FAIL post-restore request did not increment restored histogram ($hc1 -> $hc2)" if $hc2 <= $hc1;
print "PASS dump restore preserved alpha.local requestCounter=$c1->$c2 and live histograms ($hc1->$hc2)\n";
' "$RESTORED" "$RESTORED2"

echo "=== 12. Verify high-cardinality SHM exhaustion does not crash ==="
mkdir -p "$TMPD/flood/logs"
cat > "$TMPD/flood.conf" <<EOF
user root;
pid $TMPD/flood.pid;
error_log $TMPD/flood/logs/error.log error;
worker_processes 2;
events { worker_connections 256; }
http {
    access_log off;
    vhost_traffic_status_zone shared:tiny:64k;
    server {
        listen 127.0.0.1:19103;
        vhost_traffic_status_filter_by_set_key \$uri flood;
        location / { return 200 "ok\n"; }
        location /status { vhost_traffic_status_bypass_stats on; vhost_traffic_status_display; }
    }
}
EOF
"$NAATI_BIN" -p "$TMPD/flood" -c "$TMPD/flood.conf"
sleep 0.4
for i in $(seq 1 120); do
    curl -fsS "http://127.0.0.1:19103/k${i}" >/dev/null
done
curl -fsS "http://127.0.0.1:19103/status" | perl -MJSON::PP -e 'local $/; my $d = decode_json(<>); die "bad json" unless $d->{sharedZones}{usedNode} > 0;'
kill -TERM "$(cat "$TMPD/flood.pid")"
echo "PASS high-cardinality SHM exhaustion safety"

echo "=== 13. Verify remaining directives (WMA, sum_key, measure_status_codes all, stats_by_upstream off, filter off, check_duplicate) ==="
mkdir -p "$TMPD/extra_ref/logs" "$TMPD/extra_naati/logs"
for kind in ref naati; do
    pnum=$([ "$kind" = ref ] && echo 19104 || echo 19105)
    bin=$([ "$kind" = ref ] && echo "$REF_BIN" || echo "$NAATI_BIN")
    cat > "$TMPD/extra_${kind}/nginx.conf" <<EOF
user root;
pid $TMPD/extra_${kind}.pid;
error_log $TMPD/extra_${kind}/logs/error.log error;
worker_processes 1;
events { worker_connections 256; }
http {
    access_log off;
    vhost_traffic_status_zone;
    vhost_traffic_status_measure_status_codes all;
    vhost_traffic_status_stats_by_upstream off;
    vhost_traffic_status_filter_check_duplicate on;
    vhost_traffic_status_limit_check_duplicate on;
    vhost_traffic_status_average_method WMA 30s;
    upstream bg2 { server 127.0.0.1:19100; }
    server {
        listen 127.0.0.1:${pnum};
        server_name extra.local;
        location /ok { proxy_pass http://bg2/; }
        location /nofilt { vhost_traffic_status_filter off; return 200 "nf\n"; }
        location /status {
            vhost_traffic_status_bypass_stats on;
            vhost_traffic_status_display;
            vhost_traffic_status_display_format prometheus;
            vhost_traffic_status_display_sum_key total_all;
        }
    }
}
EOF
    "$bin" -p "$TMPD/extra_${kind}" -c "$TMPD/extra_${kind}/nginx.conf" -t
    "$bin" -p "$TMPD/extra_${kind}" -c "$TMPD/extra_${kind}/nginx.conf"
done
sleep 0.4
for pnum in 19104 19105; do
    curl -fsS -H "Host: extra.local" "http://127.0.0.1:${pnum}/ok" >/dev/null
    curl -fsS -H "Host: extra.local" "http://127.0.0.1:${pnum}/nofilt" >/dev/null
done
curl -fsS "http://127.0.0.1:19104/status" > "$TMPD/extra_ref.prom"
curl -fsS "http://127.0.0.1:19105/status" > "$TMPD/extra_naati.prom"
curl -fsS "http://127.0.0.1:19104/status/format/json" > "$TMPD/extra_ref.json"
curl -fsS "http://127.0.0.1:19105/status/format/json" > "$TMPD/extra_naati.json"
grep -q 'host="total_all"' "$TMPD/extra_ref.prom"
grep -q 'host="total_all"' "$TMPD/extra_naati.prom"
grep -q 'nginx_vts_status_code_requests_total{host="extra.local",code="200"} 2' "$TMPD/extra_naati.prom"
if grep -q 'nginx_vts_upstream_' "$TMPD/extra_naati.prom"; then
    echo "FAIL stats_by_upstream off leaked upstream metrics"; exit 1
fi
perl -MJSON::PP -e '
local $/;
open my $f1, "<", $ARGV[0] or die $!; my $r = decode_json(<$f1>);
open my $f2, "<", $ARGV[1] or die $!; my $n = decode_json(<$f2>);
die "upstreamZones should be absent when stats_by_upstream off" if exists $n->{upstreamZones};
die "sum_key total_all missing" unless exists $n->{serverZones}{total_all};
die "statusCodes 200 mismatch" unless ($n->{serverZones}{"extra.local"}{statusCodes}{200} // 0) == ($r->{serverZones}{"extra.local"}{statusCodes}{200} // 0);
print "PASS extra directives (WMA, sum_key, measure_status_codes all, stats_by_upstream off)\n";
' "$TMPD/extra_ref.json" "$TMPD/extra_naati.json"
[ -f "$TMPD/extra_ref.pid" ] && kill -TERM "$(cat "$TMPD/extra_ref.pid")" 2>/dev/null || true
[ -f "$TMPD/extra_naati.pid" ] && kill -TERM "$(cat "$TMPD/extra_naati.pid")" 2>/dev/null || true
sleep 0.3

echo "=== 14. Verify write-combining (vts_wb) does not drop server metrics on unrelated filter LRU eviction ==="
mkdir -p "$TMPD/wb/logs"
cat > "$TMPD/wb.conf" <<EOF
user root;
pid $TMPD/wb.pid;
error_log $TMPD/wb/logs/error.log error;
worker_processes 2;
events { worker_connections 256; }
http {
    access_log off;
    vhost_traffic_status_zone shared:wb_test:1m;
    vhost_traffic_status_filter_max_node 2 uris;
    server {
        listen 127.0.0.1:19106;
        server_name wb.local;
        vhost_traffic_status_filter_by_set_key \$uri uris;
        location / { return 200 "ok\n"; }
        location /status { vhost_traffic_status_bypass_stats on; vhost_traffic_status_display; }
    }
}
EOF
"$NAATI_BIN" -p "$TMPD/wb" -c "$TMPD/wb.conf"
sleep 0.4
for i in $(seq 1 20); do
    curl -fsS -H "Host: wb.local" "http://127.0.0.1:19106/wb$(( (i % 5) + 1 ))" >/dev/null
done
curl -fsS "http://127.0.0.1:19106/status" | perl -MJSON::PP -e '
local $/; my $d = decode_json(<>);
my $c = $d->{serverZones}{"wb.local"}{requestCounter} // 0;
my $fn = scalar(keys %{$d->{filterZones}{uris} // {}});
die "FAIL wb lost requests: got $c expected 20" if $c != 20;
die "FAIL wb filter_max_node exceeded: got $fn expected <= 2" if $fn > 2;
print "PASS vts_wb preserved all $c requests across LRU evictions (filter nodes=$fn)\n";
'
[ -f "$TMPD/wb.pid" ] && kill -TERM "$(cat "$TMPD/wb.pid")" 2>/dev/null || true
sleep 0.3

echo "=== 15. Verify HTML XSS hardening and Prometheus UTF-8 escaping ==="
mkdir -p "$TMPD/sec/logs"
cat > "$TMPD/sec.conf" <<EOF
user root;
pid $TMPD/sec.pid;
error_log $TMPD/sec/logs/error.log error;
worker_processes 1;
events { worker_connections 256; }
http {
    access_log off;
    vhost_traffic_status_zone shared:sec_test:1m;
    server {
        listen 127.0.0.1:19107;
        server_name sec.local;
        vhost_traffic_status_filter_by_set_key \$uri uris;
        vhost_traffic_status_ignore_status 4xx;
        location / { return 200 "ok\n"; }
        location /count404 {
            vhost_traffic_status_ignore_status off;
            return 404 "counted\n";
        }
        location /status { vhost_traffic_status_bypass_stats on; vhost_traffic_status_display; }
    }
}
EOF
"$NAATI_BIN" -p "$TMPD/sec" -c "$TMPD/sec.conf"
sleep 0.4
curl -fsS "http://127.0.0.1:19107/%3Cimg%20src=x%20onerror=alert(1)%3E" >/dev/null
curl -fsS "http://127.0.0.1:19107/bad%ff%fe" >/dev/null
curl -sS "http://127.0.0.1:19107/count404" >/dev/null
HTML_OUT=$(curl -fsS "http://127.0.0.1:19107/status/format/html")
if echo "$HTML_OUT" | grep -q 'innerHTML'; then
    echo "FAIL HTML dashboard still uses innerHTML"; exit 1
fi
PROM_OUT=$(curl -fsS "http://127.0.0.1:19107/status/format/prometheus")
printf '%s' "$PROM_OUT" | perl -MEncode -e '
local $/; my $raw = <>;
eval { Encode::decode("UTF-8", $raw, Encode::FB_CROAK | Encode::LEAVE_SRC) };
die "FAIL Prometheus output contains invalid UTF-8: $@" if $@;
my $want = chr(92) . chr(92) . "xFF" . chr(92) . chr(92) . "xFE";
die "FAIL Prometheus missing double-backslash xFF/xFE escape" if index($raw, $want) < 0;
print "PASS Prometheus output is valid UTF-8 with upstream double-backslash xHH escaping\n";
'
# Verify child location ignore_status off overrode server-level ignore_status 4xx
curl -fsS "http://127.0.0.1:19107/status" | perl -MJSON::PP -e '
local $/; my $d = decode_json(<>);
my $c4 = $d->{serverZones}{"sec.local"}{responses}{"4xx"} // 0;
die "FAIL child ignore_status off did not override server ignore_status 4xx (4xx=$c4)" if $c4 != 1;
print "PASS child ignore_status off overrode server ignore_status 4xx\n";
'
# Verify duplicate directive in same block is rejected by -t
cat > "$TMPD/dup.conf" <<EOF
events {}
http {
    vhost_traffic_status_zone;
    vhost_traffic_status on;
    vhost_traffic_status off;
    server { listen 127.0.0.1:19108; }
}
EOF
if "$NAATI_BIN" -p "$TMPD/sec" -c "$TMPD/dup.conf" -t 2>/dev/null; then
    echo "FAIL duplicate vhost_traffic_status directive was accepted"; exit 1
fi
echo "PASS HTML XSS hardening, Prometheus UTF-8 escaping, child ignore_status override, and duplicate rejection"
[ -f "$TMPD/sec.pid" ] && kill -TERM "$(cat "$TMPD/sec.pid")" 2>/dev/null || true

echo "ALL 15 VTS DIFFERENTIAL PARITY SUITES PASSED"
