// Copyright 2026 The naati-mod-vts Authors
// SPDX-License-Identifier: Apache-2.0
// Configuration compiler and reload bank for naati-mod-vts (vozlt/nginx-module-vts v0.2.7).
import std;
import core.sys;
import core.ext_api;
import conf.parse;
import conf.values;
import conf.http_conf;
import conf.http_compile;
import conf.http_mods;
import http.htime;
import http.hsys;

let VTS_MODULE_VERSION = "v0.2.7";

let VTS_HH_DISPLAY: i64 = HH_EXT_BASE;
let VTS_UM_BUILTIN: i64 = UM_EXT_BASE;
let VTS_UM_SET: i64 = UM_EXT_BASE + 1;

let VTS_GRP_NO: i64 = 0;   // serverZones
let VTS_GRP_UA: i64 = 1;   // upstream@alone (::nogroups)
let VTS_GRP_UG: i64 = 2;   // upstream@group
let VTS_GRP_CC: i64 = 3;   // cacheZones
let VTS_GRP_FG: i64 = 4;   // filterZones

let VTS_KEY_SEP: u8 = 0x1f;

let VTS_FMT_NONE: i64 = 0;
let VTS_FMT_JSON: i64 = 1;
let VTS_FMT_HTML: i64 = 2;
let VTS_FMT_JSONP: i64 = 3;
let VTS_FMT_PROMETHEUS: i64 = 4;

let VTS_AVG_AMM: i64 = 0;
let VTS_AVG_WMA: i64 = 1;

let VTS_IGN_OFF: u32 = 0x02;
let VTS_IGN_1XX: u32 = 0x04;
let VTS_IGN_2XX: u32 = 0x08;
let VTS_IGN_3XX: u32 = 0x10;
let VTS_IGN_4XX: u32 = 0x20;
let VTS_IGN_5XX: u32 = 0x40;

let VTS_DEFAULT_SHM_NAME = "ngx_http_vhost_traffic_status";
let VTS_DEFAULT_SHM_SIZE: i64 = 1048575; // 0xfffff (1 MiB - 1, matching upstream)
let VTS_DEFAULT_JSONP = "ngx_http_vhost_traffic_status_jsonp_callback";
let VTS_DEFAULT_SUM_KEY = "*";
let VTS_DEFAULT_AVG_PERIOD_MS: i64 = 60000;
let VTS_DEFAULT_DUMP_PERIOD_MS: i64 = 60000;
let VTS_BUCKET_MAX: i64 = 32;

// Built-in $vts_* variable indices (UM = VTS_UM_BUILTIN)
let VTS_BV_REQ: i64 = 0;
let VTS_BV_IN: i64 = 1;
let VTS_BV_OUT: i64 = 2;
let VTS_BV_1XX: i64 = 3;
let VTS_BV_2XX: i64 = 4;
let VTS_BV_3XX: i64 = 5;
let VTS_BV_4XX: i64 = 6;
let VTS_BV_5XX: i64 = 7;
let VTS_BV_RT_CTR: i64 = 8;
let VTS_BV_RT: i64 = 9;
let VTS_BV_CMISS: i64 = 10;
let VTS_BV_CBYP: i64 = 11;
let VTS_BV_CEXP: i64 = 12;
let VTS_BV_CSTALE: i64 = 13;
let VTS_BV_CUPD: i64 = 14;
let VTS_BV_CREV: i64 = 15;
let VTS_BV_CHIT: i64 = 16;
let VTS_BV_CSCARCE: i64 = 17;

struct VtsFilterRule {
    key_cv: CVal = CVal {},
    name_cv: CVal = CVal {},
    key_raw: HStr = HStr {},
    name_raw: HStr = HStr {},
    has_name: bool = false,
    loc: i64 = -1, // -1 for http main, >= 0 for location index
}

struct VtsLimitRule {
    key_cv: CVal = CVal {},
    var_cv: CVal = CVal {},
    key_raw: HStr = HStr {},
    var_raw: HStr = HStr {},
    limit_size: i64 = 0,
    code: i64 = 503,
    is_filter: bool = false,
    loc: i64 = -1, // -1 for http main, >= 0 for location index
}

struct VtsSetRule {
    uvar_idx: i64 = -1,
    val_cv: CVal = CVal {},
    loc: i64 = -1,
}

struct VtsLoc {
    enable: i64 = -1,           // -1 unset, 0 off, 1 on (default 1 when zone configured)
    filter: i64 = -1,           // default 1
    filter_host: i64 = -1,      // default 0
    filter_check_dup: i64 = -1, // default 1
    limit: i64 = -1,            // default 1
    limit_check_dup: i64 = -1,  // default 1
    format: i64 = -1,           // default VTS_FMT_JSON
    jsonp: HStr = HStr {},
    sum_key: HStr = HStr {},
    avg_method: i64 = -1,       // default VTS_AVG_AMM
    avg_period: i64 = -1,       // ms, default 60000
    bypass_limit: i64 = -1,     // default 0
    bypass_stats: i64 = -1,     // default 0
    stats_by_upstream: i64 = -1,// default 1
    ignore_status: u32 = 0,     // 0 unset; default VTS_IGN_OFF
    hist_start: i64 = -1,       // index into vts_hist_vals
    hist_n: i64 = 0,
    fk_loc: i64 = -1,           // location index owning filter_keys (-1 none)
    lt_loc: i64 = -1,           // location index owning limit_traffics (-1 none)
    lf_loc: i64 = -1,           // location index owning limit_filter_traffics (-1 none)
    sv_loc: i64 = -1,           // location index owning set_by_filter (-1 none)
    display: bool = false,
    // Per-block directive-seen flags (never inherited across vts_loc_merge)
    set_enable: bool = false,
    set_filter: bool = false,
    set_filter_host: bool = false,
    set_filter_check_dup: bool = false,
    set_limit: bool = false,
    set_limit_check_dup: bool = false,
    set_format: bool = false,
    set_jsonp: bool = false,
    set_sum_key: bool = false,
    set_avg_method: bool = false,
    set_bypass_limit: bool = false,
    set_bypass_stats: bool = false,
    set_stats_by_upstream: bool = false,
    set_ignore_status: bool = false,
    set_hist: bool = false,
}

// Active compiled configuration
var vts_enable: bool = false;
var vts_zone_set: bool = false;
var vts_shm_name: HStr = HStr {};
var vts_shm_size: i64 = VTS_DEFAULT_SHM_SIZE;
var vts_start_msec: i64 = 0;

var vts_filter_max_node: i64 = 0;
var vts_filter_max_matches: HStr[>..<] = [];

var vts_measure_all_codes: bool = false;
var vts_measure_codes: i64[>..<] = []; // sorted unique list of measured status codes (empty = disabled)

var vts_dump: bool = false;
var vts_dump_file: HStr = HStr {};
var vts_dump_period_ms: i64 = VTS_DEFAULT_DUMP_PERIOD_MS;

var vts_locs: VtsLoc[>..<] = [];
var vts_hist_vals: i64[>..<] = [];      // bucket thresholds in ms
var vts_filter_rules: VtsFilterRule[>..<] = [];
var vts_limit_rules: VtsLimitRule[>..<] = [];
var vts_set_rules: VtsSetRule[>..<] = [];

// Active SHM handle and metadata (managed transactionally across SIGHUP reload)
var vts_shm: i32 = -1;
var vts_shm_cur_name: u8[..128] = [];
var vts_shm_cur_size: i64 = 0;
var vts_shm_cur_sc_n: i64 = 0;
var vts_shm_cur_codes: i64[>..<] = [];
var vts_shm_slots: i64 = 0;
var vts_shm_stride: i64 = 0;
var vts_shm_load_ms: i64 = 0;
var vts_shm_seed: u64 = 0;

// Reload SHM staging handles
var vts_shm_old: i32 = -1;
var vts_shm_pend: i32 = -1;

// Bank for SIGHUP rollback
var vb_enable: bool = false;
var vb_zone_set: bool = false;
var vb_shm_name: HStr = HStr {};
var vb_shm_size: i64 = VTS_DEFAULT_SHM_SIZE;
var vb_start_msec: i64 = 0;
var vb_filter_max_node: i64 = 0;
var vb_filter_max_matches: HStr[>..<] = [];
var vb_measure_all_codes: bool = false;
var vb_measure_codes: i64[>..<] = [];
var vb_dump: bool = false;
var vb_dump_file: HStr = HStr {};
var vb_dump_period_ms: i64 = VTS_DEFAULT_DUMP_PERIOD_MS;
var vb_locs: VtsLoc[>..<] = [];
var vb_hist_vals: i64[>..<] = [];
var vb_filter_rules: VtsFilterRule[>..<] = [];
var vb_limit_rules: VtsLimitRule[>..<] = [];
var vb_set_rules: VtsSetRule[>..<] = [];

var vb_shm_cur_name: u8[..128] = [];
var vb_shm_cur_size: i64 = 0;
var vb_shm_cur_sc_n: i64 = 0;
var vb_shm_cur_codes: i64[>..<] = [];
var vb_shm_slots: i64 = 0;
var vb_shm_stride: i64 = 0;
var vb_shm_load_ms: i64 = 0;
var vb_shm_seed: u64 = 0;

fn vts_reg_builtin(name: const u8[:], midx: i64) {
    let op = hc_var_op(name);
    var u .= hc_uvars[op.a];
    u.declared = true;
    u.mod = VTS_UM_BUILTIN;
    u.midx = midx;
    u.nocache = true;
}

fn vts_conf_reset() {
    vts_enable = false;
    vts_zone_set = false;
    vts_shm_name = HStr {};
    vts_shm_size = VTS_DEFAULT_SHM_SIZE;
    vts_start_msec = hio_real_ms();
    vts_filter_max_node = 0;
    vts_filter_max_matches.clear();
    vts_measure_all_codes = false;
    vts_measure_codes.clear();
    vts_dump = false;
    vts_dump_file = HStr {};
    vts_dump_period_ms = VTS_DEFAULT_DUMP_PERIOD_MS;
    vts_locs.clear();
    vts_hist_vals.clear();
    vts_filter_rules.clear();
    vts_limit_rules.clear();
    vts_set_rules.clear();

    // Register all 18 upstream built-in $vts_* variables (preconfiguration).
    vts_reg_builtin("vts_request_counter", VTS_BV_REQ);
    vts_reg_builtin("vts_in_bytes", VTS_BV_IN);
    vts_reg_builtin("vts_out_bytes", VTS_BV_OUT);
    vts_reg_builtin("vts_1xx_counter", VTS_BV_1XX);
    vts_reg_builtin("vts_2xx_counter", VTS_BV_2XX);
    vts_reg_builtin("vts_3xx_counter", VTS_BV_3XX);
    vts_reg_builtin("vts_4xx_counter", VTS_BV_4XX);
    vts_reg_builtin("vts_5xx_counter", VTS_BV_5XX);
    vts_reg_builtin("vts_request_time_counter", VTS_BV_RT_CTR);
    vts_reg_builtin("vts_request_time", VTS_BV_RT);
    vts_reg_builtin("vts_cache_miss_counter", VTS_BV_CMISS);
    vts_reg_builtin("vts_cache_bypass_counter", VTS_BV_CBYP);
    vts_reg_builtin("vts_cache_expired_counter", VTS_BV_CEXP);
    vts_reg_builtin("vts_cache_stale_counter", VTS_BV_CSTALE);
    vts_reg_builtin("vts_cache_updating_counter", VTS_BV_CUPD);
    vts_reg_builtin("vts_cache_revalidated_counter", VTS_BV_CREV);
    vts_reg_builtin("vts_cache_hit_counter", VTS_BV_CHIT);
    vts_reg_builtin("vts_cache_scarce_counter", VTS_BV_CSCARCE);
}

fn vts_ensure_loc(li: i64) {
    while vts_locs.len <= li { vts_locs.push(VtsLoc {}); }
}

// Parse a decimal fixed-point number with 3 fractional digits (ngx_atofp(..., 3)):
// returns milliseconds (>= 0) or -1 on error.
fn vts_parse_atofp3(s: const u8[:]) -> i64 {
    if s.len == 0 { return -1; }
    var v: i64 = 0;
    var dot = false;
    var frac: i64 = 3;
    var digits = 0;
    for ch in s {
        if ch == '.' {
            if dot { return -1; }
            dot = true;
            continue;
        }
        if ch < '0' || ch > '9' { return -1; }
        digits++;
        if dot {
            if frac == 0 { return -1; }
            frac--;
        }
        if v > 922337203685477580 { return -1; }
        v = v * 10 + (ch - '0');
    }
    if digits == 0 { return -1; }
    while frac > 0 {
        if v > 922337203685477580 { return -1; }
        v *= 10;
        frac--;
    }
    return v;
}

fn vts_contains_str(s: const u8[:], pat: const u8[:]) -> bool {
    if pat.len == 0 || s.len < pat.len { return false; }
    for i in s.len - pat.len + 1 {
        if s[i..i + pat.len] == pat { return true; }
    }
    return false;
}

fn vts_replace_at_and_alpha(src: const u8[:], out: u8[>..]&) {
    // Upstream: first replace '@' with 0x1f, then replace "[:alpha:]" with '@'.
    var tmp: u8[>..] = [];
    for ch in src {
        if ch == '@' { tmp.push(VTS_KEY_SEP); } else { tmp.push(ch); }
    }
    var i = 0;
    while i < tmp.len {
        if i + 9 <= tmp.len && tmp[i..i + 9] == "[:alpha:]" {
            out.push('@');
            i += 9;
        } else {
            out.push(tmp[i]);
            i++;
        }
    }
}

fn vts_parse_flag(n: i64, out: i64&) -> bool {
    let v = node_arg(n, 1);
    if lower_eq(v, "on") { out = 1; return true; }
    if lower_eq(v, "off") { out = 0; return true; }
    return hc_fail(n, str("invalid value \"", v, "\" in \"", node_name(n), "\" directive, it must be \"on\" or \"off\""));
}

fn vts_parse_zone(n: i64) -> bool {
    var name: u8[>..] = [];
    name.append(VTS_DEFAULT_SHM_NAME);
    var size: i64 = VTS_DEFAULT_SHM_SIZE;
    let nargs = node_nargs(n);
    for i in 1..nargs + 1 {
        let a = node_arg(n, i);
        if hc_has_prefix(a, "shared:") {
            let rest = a[7..];
            var col = -1;
            for ch, k in rest { if ch == ':' { col = k; break; } }
            if col <= 0 { return hc_fail(n, str("invalid shared size \"", a, "\"")); }
            if col > 128 { return hc_fail(n, str("shared zone name \"", rest[..col], "\" is too long")); }
            name.clear();
            name.append(rest[..col]);
            size = ngx_parse_size(rest[col + 1..]);
            if size < 0 { return hc_fail(n, str("invalid shared size \"", a, "\"")); }
            if size < 32768 { return hc_fail(n, str("shared \"", a, "\" is too small")); }
        } else {
            return hc_fail(n, str("invalid parameter \"", a, "\""));
        }
    }
    if vts_zone_set {
        return hc_fail(n, str("vhost_traffic_status: \"", name, "\" is already bound to key"));
    }
    vts_zone_set = true;
    vts_enable = true;
    vts_shm_name = hs_add(name);
    vts_shm_size = size;
    ext_enable_stub_status();
    return true;
}

fn vts_parse_measure_codes(n: i64) -> bool {
    if vts_measure_codes.len > 0 || vts_measure_all_codes {
        return hc_dir_fail(n, "is duplicate");
    }
    let nargs = node_nargs(n);
    if nargs == 0 || (nargs >= 1 && lower_eq(node_arg(n, 1), "all")) {
        for c in 100..600 { vts_measure_codes.push(c); }
        vts_measure_all_codes = true;
        return true;
    }
    var prev: i64 = 0;
    for i in 1..nargs + 1 {
        let a = node_arg(n, i);
        let c = ngx_atoi(a);
        if c <= 0 { return hc_fail(n, str("invalid parameter \"", a, "\"")); }
        if c < prev { return hc_fail(n, "status codes must be ordered"); }
        if c < 100 || c > 599 { return hc_fail(n, str("invalid status_code \"", a, "\"")); }
        if c != prev {
            vts_measure_codes.push(c);
            prev = c;
        }
    }
    return true;
}

fn vts_parse_dump(n: i64) -> bool {
    if vts_dump { return hc_dir_fail(n, "is duplicate"); }
    vts_dump = true;
    vts_dump_file = hc_full_name(node_arg(n, 1));
    if node_nargs(n) == 2 {
        let ms = ngx_parse_time(node_arg(n, 2), false);
        if ms < 0 { return hc_fail(n, str("invalid parameter \"", node_arg(n, 2), "\"")); }
        vts_dump_period_ms = ms;
    }
    return true;
}

fn vts_parse_filter_max_node(n: i64) -> bool {
    let a1 = node_arg(n, 1);
    let maxn = ngx_atoi(a1);
    if maxn < 0 { return hc_fail(n, str("invalid number of filter_max_node \"", a1, "\"")); }
    vts_filter_max_node = maxn;
    vts_filter_max_matches.clear();
    for i in 2..node_nargs(n) + 1 {
        vts_filter_max_matches.push(hs_add(node_arg(n, i)));
    }
    return true;
}

fn vts_parse_filter_by_set_key(n: i64, level: i64, li: i64) -> bool {
    let a1 = node_arg(n, 1);
    if a1.len == 0 { return hc_fail(n, "empty key pattern"); }
    var rule = VtsFilterRule {};
    var msg: u8[>..] = [];
    if !hc_compile_cv(a1, rule.key_cv, msg) { return hc_fail(n, msg); }
    rule.key_raw = hs_add(a1);
    if node_nargs(n) == 2 {
        let a2 = node_arg(n, 2);
        if a2.len > 0 {
            msg.clear();
            if !hc_compile_cv(a2, rule.name_cv, msg) { return hc_fail(n, msg); }
            rule.name_raw = hs_add(a2);
            rule.has_name = true;
        }
    }
    rule.loc = if level == 0 { -1 } else { li };
    vts_filter_rules.push(rule);
    if level > 0 {
        vts_ensure_loc(li);
        vts_locs[li].fk_loc = li;
    }
    return true;
}

fn vts_parse_limit_traffic(n: i64, level: i64, li: i64, is_filter: bool) -> bool {
    let val_idx = if is_filter { 2 } else { 1 };
    let val = node_arg(n, val_idx);
    if val.len == 0 { return hc_fail(n, "limit_traffic() empty value pattern"); }
    if val.len > 5 && vts_contains_str(val, "$vts_") {
        return hc_fail(n, "limit_traffic() $vts_* is not allowed here");
    }
    var col = -1;
    for ch, k in val { if ch == ':' { col = k; break; } }
    if col <= 0 { return hc_fail(n, "limit_traffic() empty size pattern"); }
    let sz = ngx_parse_offset(val[col + 1..]);
    if sz < 0 { return hc_fail(n, str("limit_traffic() invalid limit size \"", val, "\"")); }
    var rule = VtsLimitRule {};
    var msg: u8[>..] = [];
    if !hc_compile_cv(val[..col], rule.var_cv, msg) { return hc_fail(n, msg); }
    rule.var_raw = hs_add(val[..col]);
    rule.limit_size = sz;
    rule.is_filter = is_filter;
    let code_idx = if is_filter { 3 } else { 2 };
    if node_nargs(n) >= code_idx {
        let c = ngx_atoi(node_arg(n, code_idx));
        if c <= 0 { return hc_fail(n, str("limit_traffic() invalid status code \"", node_arg(n, code_idx), "\"")); }
        rule.code = c;
    } else {
        rule.code = 503;
    }
    if is_filter {
        let karg = node_arg(n, 1);
        if karg.len == 0 { return hc_fail(n, "limit_traffic_by_set_key() empty key pattern"); }
        var kclean: u8[>..] = [];
        vts_replace_at_and_alpha(karg, kclean);
        msg.clear();
        if !hc_compile_cv(kclean, rule.key_cv, msg) { return hc_fail(n, msg); }
        rule.key_raw = hs_add(kclean);
    }
    rule.loc = if level == 0 { -1 } else { li };
    vts_limit_rules.push(rule);
    if level > 0 {
        vts_ensure_loc(li);
        if is_filter { vts_locs[li].lf_loc = li; } else { vts_locs[li].lt_loc = li; }
    }
    return true;
}

fn vts_parse_set_by_filter(n: i64, li: i64) -> bool {
    let vname = node_arg(n, 1);
    let expr = node_arg(n, 2);
    var ui: i64 = -1;
    let ridx = vts_set_rules.len;
    if !hm_add_var(n, vname, VTS_UM_SET, ridx, ui) { return false; }
    var cv = CVal {};
    var msg: u8[>..] = [];
    if !hc_compile_cv(expr, cv, msg) { return hc_fail(n, msg); }
    vts_set_rules.push(VtsSetRule { uvar_idx: ui, val_cv: cv, loc: li });
    vts_ensure_loc(li);
    vts_locs[li].sv_loc = li;
    return true;
}

fn vts_parse_average_method(n: i64, li: i64) -> bool {
    vts_ensure_loc(li);
    if vts_locs[li].set_avg_method { return hc_dir_fail(n, "is duplicate"); }
    let m = node_arg(n, 1);
    if lower_eq(m, "amm") { vts_locs[li].avg_method = VTS_AVG_AMM; }
    else if lower_eq(m, "wma") { vts_locs[li].avg_method = VTS_AVG_WMA; }
    else { return hc_fail(n, str("invalid parameter \"", m, "\"")); }
    if node_nargs(n) == 2 {
        let ms = ngx_parse_time(node_arg(n, 2), false);
        if ms < 0 { return hc_fail(n, str("invalid parameter \"", node_arg(n, 2), "\"")); }
        vts_locs[li].avg_period = ms;
    } else {
        vts_locs[li].avg_period = VTS_DEFAULT_AVG_PERIOD_MS;
    }
    vts_locs[li].set_avg_method = true;
    return true;
}

fn vts_parse_histogram_buckets(n: i64, li: i64) -> bool {
    vts_ensure_loc(li);
    if vts_locs[li].set_hist { return hc_dir_fail(n, "is duplicate"); }
    let start = vts_hist_vals.len;
    var count: i64 = 0;
    for i in 1..node_nargs(n) + 1 {
        if count >= VTS_BUCKET_MAX { break; }
        let a = node_arg(n, i);
        let ms = vts_parse_atofp3(a);
        if ms <= 0 { return hc_fail(n, str("invalid parameter \"", a, "\"")); }
        vts_hist_vals.push(ms);
        count++;
    }
    vts_locs[li].hist_start = start;
    vts_locs[li].hist_n = count;
    vts_locs[li].set_hist = true;
    return true;
}

fn vts_parse_ignore_status(n: i64, li: i64) -> bool {
    vts_ensure_loc(li);
    if vts_locs[li].set_ignore_status { return hc_dir_fail(n, "is duplicate"); }
    var mask: u32 = 0;
    for i in 1..node_nargs(n) + 1 {
        let a = node_arg(n, i);
        if lower_eq(a, "1xx") { mask |= VTS_IGN_1XX; }
        else if lower_eq(a, "2xx") { mask |= VTS_IGN_2XX; }
        else if lower_eq(a, "3xx") { mask |= VTS_IGN_3XX; }
        else if lower_eq(a, "4xx") { mask |= VTS_IGN_4XX; }
        else if lower_eq(a, "5xx") { mask |= VTS_IGN_5XX; }
        else if lower_eq(a, "off") { mask |= VTS_IGN_OFF; }
        else { return hc_fail(n, str("invalid value \"", a, "\" in \"vhost_traffic_status_ignore_status\" directive")); }
    }
    vts_locs[li].ignore_status = mask;
    vts_locs[li].set_ignore_status = true;
    return true;
}

fn vts_http_apply(n: i64, level: i64, li: i64, si: i64, handled: bool&) -> bool {
    let name = node_name(n);
    if !hc_has_prefix(name, "vhost_traffic_status") { return true; }
    handled = true;
    vts_ensure_loc(li);

    if name == "vhost_traffic_status_zone" { return vts_parse_zone(n); }
    if name == "vhost_traffic_status_measure_status_codes" { return vts_parse_measure_codes(n); }
    if name == "vhost_traffic_status_dump" { return vts_parse_dump(n); }
    if name == "vhost_traffic_status_filter_max_node" { return vts_parse_filter_max_node(n); }
    if name == "vhost_traffic_status_filter_by_set_key" { return vts_parse_filter_by_set_key(n, level, li); }
    if name == "vhost_traffic_status_limit_traffic" { return vts_parse_limit_traffic(n, level, li, false); }
    if name == "vhost_traffic_status_limit_traffic_by_set_key" { return vts_parse_limit_traffic(n, level, li, true); }
    if name == "vhost_traffic_status_set_by_filter" { return vts_parse_set_by_filter(n, li); }
    if name == "vhost_traffic_status_average_method" { return vts_parse_average_method(n, li); }
    if name == "vhost_traffic_status_histogram_buckets" { return vts_parse_histogram_buckets(n, li); }
    if name == "vhost_traffic_status_ignore_status" { return vts_parse_ignore_status(n, li); }

    if name == "vhost_traffic_status_display" {
        hc_locs[li].handler = VTS_HH_DISPLAY;
        vts_locs[li].display = true;
        return true;
    }
    if name == "vhost_traffic_status_display_format" {
        if vts_locs[li].set_format { return hc_dir_fail(n, "is duplicate"); }
        let v = node_arg(n, 1);
        if lower_eq(v, "json") { vts_locs[li].format = VTS_FMT_JSON; }
        else if lower_eq(v, "html") { vts_locs[li].format = VTS_FMT_HTML; }
        else if lower_eq(v, "jsonp") { vts_locs[li].format = VTS_FMT_JSONP; }
        else if lower_eq(v, "prometheus") { vts_locs[li].format = VTS_FMT_PROMETHEUS; }
        else { return hc_fail(n, str("invalid value \"", v, "\" in \"vhost_traffic_status_display_format\" directive")); }
        vts_locs[li].set_format = true;
        return true;
    }
    if name == "vhost_traffic_status_display_jsonp" {
        if vts_locs[li].set_jsonp { return hc_dir_fail(n, "is duplicate"); }
        vts_locs[li].jsonp = hs_add(node_arg(n, 1));
        vts_locs[li].set_jsonp = true;
        return true;
    }
    if name == "vhost_traffic_status_display_sum_key" {
        if vts_locs[li].set_sum_key { return hc_dir_fail(n, "is duplicate"); }
        vts_locs[li].sum_key = hs_add(node_arg(n, 1));
        vts_locs[li].set_sum_key = true;
        return true;
    }

    var fl: i64 = 0;
    if !vts_parse_flag(n, fl) { return false; }
    if name == "vhost_traffic_status" {
        if vts_locs[li].set_enable { return hc_dir_fail(n, "is duplicate"); }
        vts_locs[li].enable = fl; vts_locs[li].set_enable = true; return true;
    }
    if name == "vhost_traffic_status_filter" {
        if vts_locs[li].set_filter { return hc_dir_fail(n, "is duplicate"); }
        vts_locs[li].filter = fl; vts_locs[li].set_filter = true; return true;
    }
    if name == "vhost_traffic_status_filter_by_host" {
        if vts_locs[li].set_filter_host { return hc_dir_fail(n, "is duplicate"); }
        vts_locs[li].filter_host = fl; vts_locs[li].set_filter_host = true; return true;
    }
    if name == "vhost_traffic_status_filter_check_duplicate" {
        if vts_locs[li].set_filter_check_dup { return hc_dir_fail(n, "is duplicate"); }
        vts_locs[li].filter_check_dup = fl; vts_locs[li].set_filter_check_dup = true; return true;
    }
    if name == "vhost_traffic_status_limit" {
        if vts_locs[li].set_limit { return hc_dir_fail(n, "is duplicate"); }
        vts_locs[li].limit = fl; vts_locs[li].set_limit = true; return true;
    }
    if name == "vhost_traffic_status_limit_check_duplicate" {
        if vts_locs[li].set_limit_check_dup { return hc_dir_fail(n, "is duplicate"); }
        vts_locs[li].limit_check_dup = fl; vts_locs[li].set_limit_check_dup = true; return true;
    }
    if name == "vhost_traffic_status_bypass_limit" {
        if vts_locs[li].set_bypass_limit { return hc_dir_fail(n, "is duplicate"); }
        vts_locs[li].bypass_limit = fl; vts_locs[li].set_bypass_limit = true; return true;
    }
    if name == "vhost_traffic_status_bypass_stats" {
        if vts_locs[li].set_bypass_stats { return hc_dir_fail(n, "is duplicate"); }
        vts_locs[li].bypass_stats = fl; vts_locs[li].set_bypass_stats = true; return true;
    }
    if name == "vhost_traffic_status_stats_by_upstream" {
        if vts_locs[li].set_stats_by_upstream { return hc_dir_fail(n, "is duplicate"); }
        vts_locs[li].stats_by_upstream = fl; vts_locs[li].set_stats_by_upstream = true; return true;
    }
    return hc_unsupported(n);
}

fn vts_loc_merge(parent_li: i64, child_li: i64) {
    vts_ensure_loc(child_li);
    if parent_li < 0 {
        // Root http{} location initialized before block statements run.
        return;
    }
    vts_ensure_loc(parent_li);
    let P = vts_locs[parent_li];
    var C .= vts_locs[child_li];
    if C.enable < 0 { C.enable = P.enable; }
    if C.filter < 0 { C.filter = P.filter; }
    if C.filter_host < 0 { C.filter_host = P.filter_host; }
    if C.filter_check_dup < 0 { C.filter_check_dup = P.filter_check_dup; }
    if C.limit < 0 { C.limit = P.limit; }
    if C.limit_check_dup < 0 { C.limit_check_dup = P.limit_check_dup; }
    if C.format < 0 { C.format = P.format; }
    if C.jsonp.len == 0 { C.jsonp = P.jsonp; }
    if C.sum_key.len == 0 { C.sum_key = P.sum_key; }
    if C.avg_method < 0 { C.avg_method = P.avg_method; }
    if C.avg_period < 0 { C.avg_period = P.avg_period; }
    if C.bypass_limit < 0 { C.bypass_limit = P.bypass_limit; }
    if C.bypass_stats < 0 { C.bypass_stats = P.bypass_stats; }
    if C.stats_by_upstream < 0 { C.stats_by_upstream = P.stats_by_upstream; }
    if C.ignore_status == 0 { C.ignore_status = P.ignore_status; }
    if C.hist_start < 0 { C.hist_start = P.hist_start; C.hist_n = P.hist_n; }
    if C.fk_loc < 0 { C.fk_loc = P.fk_loc; }
    if C.lt_loc < 0 { C.lt_loc = P.lt_loc; }
    if C.lf_loc < 0 { C.lf_loc = P.lf_loc; }
    if C.sv_loc < 0 { C.sv_loc = P.sv_loc; }
    // Child block's own directive-seen flags always start clear.
    C.set_enable = false;
    C.set_filter = false;
    C.set_filter_host = false;
    C.set_filter_check_dup = false;
    C.set_limit = false;
    C.set_limit_check_dup = false;
    C.set_format = false;
    C.set_jsonp = false;
    C.set_sum_key = false;
    C.set_avg_method = false;
    C.set_bypass_limit = false;
    C.set_bypass_stats = false;
    C.set_stats_by_upstream = false;
    C.set_ignore_status = false;
    C.set_hist = false;
}

fn vts_dedup_filters() {
    if vts_filter_rules.len <= 1 { return; }
    var out: VtsFilterRule[>..<] = [];
    for r in vts_filter_rules {
        let check_dup = if r.loc < 0 {
            if vts_locs.len > 0 { vts_locs[0].filter_check_dup != 0 } else { true }
        } else {
            vts_locs[r.loc].filter_check_dup != 0
        };
        var dup = false;
        if check_dup {
            for e in out {
                if e.loc == r.loc && hs(e.key_raw) == hs(r.key_raw) && hs(e.name_raw) == hs(r.name_raw) {
                    dup = true;
                    break;
                }
            }
        }
        if !dup { out.push(r); }
    }
    vts_filter_rules.clear();
    for e in out { vts_filter_rules.push(e); }
}

fn vts_dedup_limits() {
    if vts_limit_rules.len <= 1 { return; }
    var out: VtsLimitRule[>..<] = [];
    for r in vts_limit_rules {
        let check_dup = if r.loc < 0 {
            if vts_locs.len > 0 { vts_locs[0].limit_check_dup != 0 } else { true }
        } else {
            vts_locs[r.loc].limit_check_dup != 0
        };
        var dup = false;
        if check_dup {
            for e in out {
                if e.loc == r.loc && e.is_filter == r.is_filter
                    && hs(e.key_raw) == hs(r.key_raw) && hs(e.var_raw) == hs(r.var_raw) {
                    dup = true;
                    break;
                }
            }
        }
        if !dup { out.push(r); }
    }
    vts_limit_rules.clear();
    for e in out { vts_limit_rules.push(e); }
}

fn vts_conf_finish() -> bool {
    vts_ensure_loc(hc_locs.len - 1);
    let def_jsonp = hs_add(VTS_DEFAULT_JSONP);
    let def_sum = hs_add(VTS_DEFAULT_SUM_KEY);
    // Finalize defaults on every location matching upstream ngx_http_vhost_traffic_status_merge_loc_conf.
    for &L in vts_locs {
        if L.enable < 0 { L.enable = 1; }
        if L.filter < 0 { L.filter = 1; }
        if L.filter_host < 0 { L.filter_host = 0; }
        if L.filter_check_dup < 0 { L.filter_check_dup = 1; }
        if L.limit < 0 { L.limit = 1; }
        if L.limit_check_dup < 0 { L.limit_check_dup = 1; }
        if L.format < 0 { L.format = VTS_FMT_JSON; }
        if L.jsonp.len == 0 { L.jsonp = def_jsonp; }
        if L.sum_key.len == 0 { L.sum_key = def_sum; }
        if L.avg_method < 0 { L.avg_method = VTS_AVG_AMM; }
        if L.avg_period < 0 { L.avg_period = VTS_DEFAULT_AVG_PERIOD_MS; }
        if L.bypass_limit < 0 { L.bypass_limit = 0; }
        if L.bypass_stats < 0 { L.bypass_stats = 0; }
        if L.stats_by_upstream < 0 { L.stats_by_upstream = 1; }
        if L.ignore_status == 0 { L.ignore_status = VTS_IGN_OFF; }
    }
    vts_dedup_filters();
    vts_dedup_limits();
    return true;
}

fn vts_loc_fast_hdr_ok(li: i64) -> bool {
    return true;
}

fn vts_loc_fast_cache_ok(li: i64) -> bool {
    if !vts_enable { return true; }
    if li < 0 || li >= vts_locs.len { return true; }
    let L .= vts_locs[li];
    if L.enable == 1 && L.bypass_stats == 0 { return false; }
    if L.limit == 1 && L.bypass_limit == 0 && (vts_limit_rules.len > 0) { return false; }
    if L.sv_loc >= 0 { return false; }
    return true;
}

fn vts_bank_clear_backup() {
    vb_filter_max_matches.clear();
    vb_measure_codes.clear();
    vb_locs.clear();
    vb_hist_vals.clear();
    vb_filter_rules.clear();
    vb_limit_rules.clear();
    vb_set_rules.clear();
    vb_shm_cur_name.clear();
    vb_shm_cur_codes.clear();
    vts_shm_old = -1;
}

fn vts_bank_save() {
    vb_enable = vts_enable;
    vb_zone_set = vts_zone_set;
    vb_shm_name = vts_shm_name;
    vb_shm_size = vts_shm_size;
    vb_start_msec = vts_start_msec;
    vb_filter_max_node = vts_filter_max_node;
    vb_filter_max_matches.clear(); for x in vts_filter_max_matches { vb_filter_max_matches.push(x); }
    vb_measure_all_codes = vts_measure_all_codes;
    vb_measure_codes.clear(); for x in vts_measure_codes { vb_measure_codes.push(x); }
    vb_dump = vts_dump;
    vb_dump_file = vts_dump_file;
    vb_dump_period_ms = vts_dump_period_ms;
    vb_locs.clear(); for x in vts_locs { vb_locs.push(x); }
    vb_hist_vals.clear(); for x in vts_hist_vals { vb_hist_vals.push(x); }
    vb_filter_rules.clear(); for x in vts_filter_rules { vb_filter_rules.push(x); }
    vb_limit_rules.clear(); for x in vts_limit_rules { vb_limit_rules.push(x); }
    vb_set_rules.clear(); for x in vts_set_rules { vb_set_rules.push(x); }

    // Snapshot active SHM handle and metadata; live SHM is never destroyed before commit.
    vts_shm_old = vts_shm;
    vts_shm_pend = -1;
    vb_shm_cur_name.clear(); vb_shm_cur_name.append(vts_shm_cur_name[..]);
    vb_shm_cur_size = vts_shm_cur_size;
    vb_shm_cur_sc_n = vts_shm_cur_sc_n;
    vb_shm_cur_codes.clear(); for x in vts_shm_cur_codes { vb_shm_cur_codes.push(x); }
    vb_shm_slots = vts_shm_slots;
    vb_shm_stride = vts_shm_stride;
    vb_shm_load_ms = vts_shm_load_ms;
    vb_shm_seed = vts_shm_seed;
}

// Called BEFORE vts_bank_restore() on failed SIGHUP: release ONLY candidate resources allocated
// during the failed reload attempt; never touch vb_* backup vectors!
fn vts_bank_discard() {
    if vts_shm_pend >= 0 {
        shm_destroy(vts_shm_pend);
        vts_shm_pend = -1;
    }
}

fn vts_bank_restore() {
    vts_enable = vb_enable;
    vts_zone_set = vb_zone_set;
    vts_shm_name = vb_shm_name;
    vts_shm_size = vb_shm_size;
    vts_start_msec = vb_start_msec;
    vts_filter_max_node = vb_filter_max_node;
    vts_filter_max_matches.clear(); for x in vb_filter_max_matches { vts_filter_max_matches.push(x); }
    vts_measure_all_codes = vb_measure_all_codes;
    vts_measure_codes.clear(); for x in vb_measure_codes { vts_measure_codes.push(x); }
    vts_dump = vb_dump;
    vts_dump_file = vb_dump_file;
    vts_dump_period_ms = vb_dump_period_ms;
    vts_locs.clear(); for x in vb_locs { vts_locs.push(x); }
    vts_hist_vals.clear(); for x in vb_hist_vals { vts_hist_vals.push(x); }
    vts_filter_rules.clear(); for x in vb_filter_rules { vts_filter_rules.push(x); }
    vts_limit_rules.clear(); for x in vb_limit_rules { vts_limit_rules.push(x); }
    vts_set_rules.clear(); for x in vb_set_rules { vts_set_rules.push(x); }

    vts_shm = vts_shm_old;
    vts_shm_cur_name.clear(); vts_shm_cur_name.append(vb_shm_cur_name[..]);
    vts_shm_cur_size = vb_shm_cur_size;
    vts_shm_cur_sc_n = vb_shm_cur_sc_n;
    vts_shm_cur_codes.clear(); for x in vb_shm_cur_codes { vts_shm_cur_codes.push(x); }
    vts_shm_slots = vb_shm_slots;
    vts_shm_stride = vb_shm_stride;
    vts_shm_load_ms = vb_shm_load_ms;
    vts_shm_seed = vb_shm_seed;
    vts_bank_clear_backup();
}

fn vts_bank_commit() {
    if vts_shm_old >= 0 && vts_shm_old != vts_shm {
        shm_destroy(vts_shm_old);
    }
    vts_shm_pend = -1;
    vts_bank_clear_backup();
}
