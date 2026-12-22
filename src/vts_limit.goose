// Copyright 2026 The naati-mod-vts Authors
// SPDX-License-Identifier: Apache-2.0
// Traffic limiting (PREACCESS), set_by_filter (ACCESS), and $vts_* variable evaluation for naati-mod-vts.
import std;
import core.sys;
import conf.values;
import conf.http_conf;
import conf.http_upstream;
import http.hreq;
import http.htime;
import http.hstate;
import http.hvar;
import http.hout;
import http.hrewrite;
import ext.vts.vts_conf;
import ext.vts.vts_shm;
import ext.vts.vts_log;

fn vts_node_limit_member(slot: i64, member: const u8[:]) -> i64 {
    let off = vts_slot_off(slot);
    if member == "request" { return shm_load(vts_shm, off + VSO_REQ); }
    if member == "in" { return shm_load(vts_shm, off + VSO_IN); }
    if member == "out" { return shm_load(vts_shm, off + VSO_OUT); }
    if member == "1xx" { return shm_load(vts_shm, off + VSO_1XX); }
    if member == "2xx" { return shm_load(vts_shm, off + VSO_2XX); }
    if member == "3xx" { return shm_load(vts_shm, off + VSO_3XX); }
    if member == "4xx" { return shm_load(vts_shm, off + VSO_4XX); }
    if member == "5xx" { return shm_load(vts_shm, off + VSO_5XX); }
    if member == "cache_miss" { return shm_load(vts_shm, off + VSO_CMISS); }
    if member == "cache_bypass" { return shm_load(vts_shm, off + VSO_CBYP); }
    if member == "cache_expired" { return shm_load(vts_shm, off + VSO_CEXP); }
    if member == "cache_stale" { return shm_load(vts_shm, off + VSO_CSTALE); }
    if member == "cache_updating" { return shm_load(vts_shm, off + VSO_CUPD); }
    if member == "cache_revalidated" { return shm_load(vts_shm, off + VSO_CREV); }
    if member == "cache_hit" { return shm_load(vts_shm, off + VSO_CHIT); }
    if member == "cache_scarce" { return shm_load(vts_shm, off + VSO_CSCARCE); }
    return 0;
}

// Parse limit_traffic_by_set_key key: optional leading "NO\x1f"/"FG\x1f"/"UA\x1f"/"UG\x1f"/"CC\x1f"
// or default FG (filter_group\x1fzone) / NO (server).
fn vts_parse_limit_key(raw: const u8[:], out_group: i64&, out_key: u8[>..<]&) {
    out_key.clear();
    if raw.len >= 3 && raw[2] == VTS_KEY_SEP {
        let p = raw[0..2];
        if p == "NO" { out_group = VTS_GRP_NO; out_key.append(raw[3..]); return; }
        if p == "UA" { out_group = VTS_GRP_UA; out_key.append(raw[3..]); return; }
        if p == "UG" { out_group = VTS_GRP_UG; out_key.append(raw[3..]); return; }
        if p == "CC" { out_group = VTS_GRP_CC; out_key.append(raw[3..]); return; }
        if p == "FG" { out_group = VTS_GRP_FG; out_key.append(raw[3..]); return; }
    }
    // Upstream limit_traffic_by_set_key uses raw key as FG if it contains 0x1f, else NO
    var has_sep = false;
    for ch in raw { if ch == VTS_KEY_SEP { has_sep = true; break; } }
    out_group = if has_sep { VTS_GRP_FG } else { VTS_GRP_NO };
    out_key.append(raw);
}

fn vts_check_limits(r: Req&, owner_loc: i64, is_filter: bool) -> i64 {
    var mval: u8[>..<] = [];
    var kval: u8[>..<] = [];
    var sname: u8[>..<] = [];
    var lkey: u8[>..<] = [];
    for rule in vts_limit_rules {
        if rule.loc != owner_loc || rule.is_filter != is_filter { continue; }
        mval.clear();
        http_eval_cv(r, rule.var_cv, mval);
        if mval.len == 0 { continue; }
        var slot: i64 = -1;
        if is_filter {
            kval.clear();
            http_eval_cv(r, rule.key_cv, kval);
            if kval.len == 0 { continue; }
            var grp: i64 = VTS_GRP_FG;
            vts_parse_limit_key(kval[..], grp, lkey);
            slot = vts_find_slot(grp, lkey[..]);
        } else {
            vts_find_server_name(r, sname);
            slot = vts_find_slot(VTS_GRP_NO, sname[..]);
        }
        if slot < 0 { continue; }
        let used = vts_node_limit_member(slot, mval[..]);
        if used > rule.limit_size {
            return rule.code;
        }
    }
    return RC_DECLINED;
}

fn vts_preaccess(r: Req&) -> i64 {
    if !vts_enable || vts_shm < 0 || vts_limit_rules.len == 0 { return RC_DECLINED; }
    vts_wb_flush_all();
    let li = r.loc;
    if li < 0 || li >= vts_locs.len { return RC_DECLINED; }
    let L .= vts_locs[li];
    if L.limit != 1 || L.bypass_limit == 1 { return RC_DECLINED; }

    var rc = vts_check_limits(r, -1, false);
    if rc != RC_DECLINED { return rc; }
    if L.lt_loc >= 0 {
        rc = vts_check_limits(r, L.lt_loc, false);
        if rc != RC_DECLINED { return rc; }
    }
    rc = vts_check_limits(r, -1, true);
    if rc != RC_DECLINED { return rc; }
    if L.lf_loc >= 0 {
        rc = vts_check_limits(r, L.lf_loc, true);
        if rc != RC_DECLINED { return rc; }
    }
    return RC_DECLINED;
}

// ---- set_by_filter & $vts_* variables ----

fn vts_parse_group_str(s: const u8[:]) -> i64 {
    if lower_eq(s, "server") { return VTS_GRP_NO; }
    if lower_eq(s, "upstream@alone") || lower_eq(s, "upstream%40alone") { return VTS_GRP_UA; }
    if lower_eq(s, "upstream@group") || lower_eq(s, "upstream%40group") { return VTS_GRP_UG; }
    if lower_eq(s, "cache") { return VTS_GRP_CC; }
    if lower_eq(s, "filter") { return VTS_GRP_FG; }
    return -2;
}

fn vts_decode_zone_arg(src: const u8[:], out: u8[>..<]&) {
    var tmp: u8[>..<] = [];
    var i = 0;
    while i < src.len {
        if src[i] == '%' && i + 2 < src.len {
            let a = src[i + 1];
            let b = src[i + 2];
            if a == '2' && (b == 'A' || b == 'a') { tmp.push('*'); i += 3; continue; }
            if a == '3' && (b == 'A' || b == 'a') { tmp.push(':'); i += 3; continue; }
            if a == '4' && b == '0' { tmp.push('@'); i += 3; continue; }
        }
        tmp.push(src[i]);
        i++;
    }
    var tmp2: u8[>..<] = [];
    for ch in tmp { if ch == '@' { tmp2.push(VTS_KEY_SEP); } else { tmp2.push(ch); } }
    out.clear();
    i = 0;
    while i < tmp2.len {
        if i + 9 <= tmp2.len && tmp2[i..i + 9] == "[:alpha:]" {
            out.push('@');
            i += 9;
        } else if i + 9 <= tmp2.len && tmp2[i..i + 9] == "[:slash:]" {
            out.push('/');
            i += 9;
        } else {
            out.push(tmp2[i]);
            i++;
        }
    }
}

fn vts_lookup_upstream_peer(group: i64, zone: const u8[:], weight: i64&, max_fails: i64&, fail_timeout: i64&, backup: bool&, down: bool&) -> bool {
    weight = 0; max_fails = 0; fail_timeout = 0; backup = false; down = false;
    if group == VTS_GRP_UA { return true; }
    var sep = -1;
    for ch, i in zone { if ch == VTS_KEY_SEP { sep = i; break; } }
    if sep <= 0 || sep + 1 >= zone.len { return false; }
    let gname = zone[..sep];
    let pname = zone[sep + 1..];
    for &b in up_blocks {
        if !b.explicit || b.port != 0 { continue; }
        if hs(b.name) != gname { continue; }
        for k in b.p_n {
            let p .= up_peers[b.p_start + k];
            if hs(p.name) == pname {
                weight = p.weight; max_fails = p.max_fails; fail_timeout = p.fail_timeout;
                backup = false; down = p.down;
                return true;
            }
        }
        for k in b.b_n {
            let p .= up_peers[b.b_start + k];
            if hs(p.name) == pname {
                weight = p.weight; max_fails = p.max_fails; fail_timeout = p.fail_timeout;
                backup = true; down = p.down;
                return true;
            }
        }
        return false;
    }
    return false;
}

fn vts_eval_set_expr(r: Req&, expr: const u8[:], out: u8[>..<]&) -> bool {
    // Format: "<group>/<zone>/<member>"
    var s1 = -1;
    var s2 = -1;
    for ch, i in expr {
        if ch == '/' {
            if s1 < 0 { s1 = i; }
            else if s2 < 0 { s2 = i; break; }
        }
    }
    if s1 <= 0 || s2 <= s1 + 1 || s2 + 1 >= expr.len { return false; }
    let grp = vts_parse_group_str(expr[..s1]);
    if grp < 0 { return false; }
    var zkey: u8[>..<] = [];
    vts_decode_zone_arg(expr[s1 + 1..s2], zkey);
    let member = expr[s2 + 1..];

    var wt: i64 = 0; var mf: i64 = 0; var ft: i64 = 0; var bk = false; var dn = false;
    if grp == VTS_GRP_UG || grp == VTS_GRP_UA {
        if !vts_lookup_upstream_peer(grp, zkey[..], wt, mf, ft, bk, dn) { return false; }
    }
    let slot = vts_find_slot(grp, zkey[..]);
    if slot < 0 { return false; }
    var snap = VtsSnap {};
    if !vts_read_snap(slot, snap) { return false; }
    if r.loc < 0 || r.loc >= vts_locs.len { return false; }
    let L .= vts_locs[r.loc];
    var val: i64 = 0;
    if member == "requestCounter" { val = snap.req; }
    else if member == "requestMsecCounter" { val = snap.req_ms; }
    else if member == "requestMsec" { val = vts_tq_average(snap.rtq[..], snap.rtq_pos, L.avg_method, L.avg_period, ht_ms); }
    else if member == "responseMsecCounter" { val = snap.up_ms; }
    else if member == "responseMsec" { val = vts_tq_average(snap.utq[..], snap.utq_pos, L.avg_method, L.avg_period, ht_ms); }
    else if member == "inBytes" { val = snap.in_b; }
    else if member == "outBytes" { val = snap.out_b; }
    else if member == "1xx" { val = snap.s1xx; }
    else if member == "2xx" { val = snap.s2xx; }
    else if member == "3xx" { val = snap.s3xx; }
    else if member == "4xx" { val = snap.s4xx; }
    else if member == "5xx" { val = snap.s5xx; }
    else if member == "cacheMaxSize" { val = snap.c_max; }
    else if member == "cacheUsedSize" { val = snap.c_used; }
    else if member == "cacheMiss" { val = snap.c_miss; }
    else if member == "cacheBypass" { val = snap.c_bypass; }
    else if member == "cacheExpired" { val = snap.c_expired; }
    else if member == "cacheStale" { val = snap.c_stale; }
    else if member == "cacheUpdating" { val = snap.c_updating; }
    else if member == "cacheRevalidated" { val = snap.c_revalidated; }
    else if member == "cacheHit" { val = snap.c_hit; }
    else if member == "cacheScarce" { val = snap.c_scarce; }
    else if grp == VTS_GRP_UG || grp == VTS_GRP_UA {
        if member == "weight" { val = wt; }
        else if member == "maxFails" { val = mf; }
        else if member == "failTimeout" { val = ft; }
        else if member == "backup" { val = if bk { 1 } else { 0 }; }
        else if member == "down" { val = if dn { 1 } else { 0 }; }
    }
    format(out, val);
    return true;
}

fn vts_access(r: Req&) -> i64 {
    if !vts_enable || vts_shm < 0 || vts_set_rules.len == 0 { return RC_DECLINED; }
    vts_wb_flush_all();
    let li = r.loc;
    if li < 0 || li >= vts_locs.len { return RC_DECLINED; }
    let L .= vts_locs[li];
    if L.filter != 1 || L.sv_loc < 0 { return RC_DECLINED; }
    var expr: u8[>..<] = [];
    var val: u8[>..<] = [];
    for rule in vts_set_rules {
        if rule.loc != L.sv_loc { continue; }
        expr.clear();
        http_eval_cv(r, rule.val_cv, expr);
        val.clear();
        if vts_eval_set_expr(r, expr[..], val) {
            hr_uvar_put(r, rule.uvar_idx, val[..]);
        } else {
            hr_uvar_put_nf(r, rule.uvar_idx);
        }
    }
    return RC_DECLINED;
}

fn vts_var_eval(r: Req&, mod: i64, midx: i64, out: u8[>..<]&) -> bool {
    if !vts_enable || vts_shm < 0 { return false; }
    if mod == VTS_UM_SET { return false; }
    if mod != VTS_UM_BUILTIN { return false; }
    vts_wb_flush_all();
    var sname: u8[>..<] = [];
    vts_find_server_name(r, sname);
    let slot = vts_find_slot(VTS_GRP_NO, sname[..]);
    if slot < 0 { return false; }
    let off = vts_slot_off(slot);
    var val: i64 = 0;
    if midx == VTS_BV_RT {
        if r.loc < 0 || r.loc >= vts_locs.len { return false; }
        var snap = VtsSnap {};
        if !vts_read_snap(slot, snap) { return false; }
        let L .= vts_locs[r.loc];
        val = vts_tq_average(snap.rtq[..], snap.rtq_pos, L.avg_method, L.avg_period, ht_ms);
    } else {
        val = match midx {
            VTS_BV_REQ => shm_load(vts_shm, off + VSO_REQ),
            VTS_BV_IN => shm_load(vts_shm, off + VSO_IN),
            VTS_BV_OUT => shm_load(vts_shm, off + VSO_OUT),
            VTS_BV_1XX => shm_load(vts_shm, off + VSO_1XX),
            VTS_BV_2XX => shm_load(vts_shm, off + VSO_2XX),
            VTS_BV_3XX => shm_load(vts_shm, off + VSO_3XX),
            VTS_BV_4XX => shm_load(vts_shm, off + VSO_4XX),
            VTS_BV_5XX => shm_load(vts_shm, off + VSO_5XX),
            VTS_BV_RT_CTR => shm_load(vts_shm, off + VSO_REQ_MS),
            VTS_BV_CMISS => shm_load(vts_shm, off + VSO_CMISS),
            VTS_BV_CBYP => shm_load(vts_shm, off + VSO_CBYP),
            VTS_BV_CEXP => shm_load(vts_shm, off + VSO_CEXP),
            VTS_BV_CSTALE => shm_load(vts_shm, off + VSO_CSTALE),
            VTS_BV_CUPD => shm_load(vts_shm, off + VSO_CUPD),
            VTS_BV_CREV => shm_load(vts_shm, off + VSO_CREV),
            VTS_BV_CHIT => shm_load(vts_shm, off + VSO_CHIT),
            VTS_BV_CSCARCE => shm_load(vts_shm, off + VSO_CSCARCE),
            _ => 0,
        };
    }
    format(out, val);
    return true;
}
