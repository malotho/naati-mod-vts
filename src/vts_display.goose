// Copyright 2026 The naati-mod-vts Authors
// SPDX-License-Identifier: Apache-2.0
// Display (JSON, JSONP, Prometheus, HTML) and /control handlers for naati-mod-vts (vozlt/nginx-module-vts v0.2.7).
import std;
import core.sys;
import core.build_conf;
import conf.values;
import conf.http_conf;
import conf.http_upstream;
import http.hsys;
import http.hreq;
import http.htime;
import http.hstate;
import http.hvar;
import http.hout;
import http.hmods;
import http.hconn;
import ext.vts.vts_conf;
import ext.vts.vts_shm;
import ext.vts.vts_limit;

let VTS_MAX_INT_STR = "18446744073709551615";

fn vts_esc_json(out: u8[>..<]&, s: const u8[:]) {
    let hex = "0123456789abcdef";
    var i: i64 = 0;
    while i < s.len {
        let ch = s[i];
        if ch < 0x80 {
            if ch == '"' { out.append("\\\""); }
            else if ch == 92 { out.append("\\\\"); }
            else if ch == 8 { out.append("\\b"); }
            else if ch == 12 { out.append("\\f"); }
            else if ch == 10 { out.append("\\n"); }
            else if ch == 13 { out.append("\\r"); }
            else if ch == 9 { out.append("\\t"); }
            else if ch < 32 {
                out.append("\\u00");
                out.push(hex[ch >> 4]);
                out.push(hex[ch & 15]);
            } else {
                out.push(ch);
            }
            i++;
            continue;
        }
        var valid_len: i64 = 0;
        if ch >= 0xc2 && ch <= 0xdf && i + 1 < s.len {
            let b1 = s[i + 1];
            if (b1 & 0xc0) == 0x80 { valid_len = 2; }
        } else if ch >= 0xe0 && ch <= 0xef && i + 2 < s.len {
            let b1 = s[i + 1];
            let b2 = s[i + 2];
            if (b1 & 0xc0) == 0x80 && (b2 & 0xc0) == 0x80 {
                let cp = (((ch & 0x0f) as u32) << 12) | (((b1 & 0x3f) as u32) << 6) | (b2 & 0x3f);
                if cp >= 0x800 && !(cp >= 0xd800 && cp <= 0xdfff) { valid_len = 3; }
            }
        } else if ch >= 0xf0 && ch <= 0xf4 && i + 3 < s.len {
            let b1 = s[i + 1];
            let b2 = s[i + 2];
            let b3 = s[i + 3];
            if (b1 & 0xc0) == 0x80 && (b2 & 0xc0) == 0x80 && (b3 & 0xc0) == 0x80 {
                let cp = (((ch & 0x07) as u32) << 18) | (((b1 & 0x3f) as u32) << 12) | (((b2 & 0x3f) as u32) << 6) | (b3 & 0x3f);
                if cp >= 0x10000 && cp <= 0x10ffff { valid_len = 4; }
            }
        }
        if valid_len > 0 {
            out.append(s[i..i + valid_len]);
            i += valid_len;
        } else {
            out.append("\\u00");
            out.push(hex[(ch >> 4) & 15]);
            out.push(hex[ch & 15]);
            i++;
        }
    }
}

fn vts_esc_prom(out: u8[>..<]&, s: const u8[:]) {
    let hex = "0123456789ABCDEF";
    var i: i64 = 0;
    while i < s.len {
        let b0 = s[i];
        if b0 < 0x80 {
            if b0 == 92 { out.append("\\\\"); }
            else if b0 == '"' { out.append("\\\""); }
            else if b0 == 10 { out.append("\\n"); }
            else if b0 == 13 { out.append("\\\\x0D"); }
            else { out.push(b0); }
            i++;
            continue;
        }
        // Validate strict RFC 3629 UTF-8; escape invalid bytes as \\xHH (matching upstream v0.2.7).
        var valid_len: i64 = 0;
        if b0 >= 0xc2 && b0 <= 0xdf && i + 1 < s.len {
            let b1 = s[i + 1];
            if (b1 & 0xc0) == 0x80 { valid_len = 2; }
        } else if b0 >= 0xe0 && b0 <= 0xef && i + 2 < s.len {
            let b1 = s[i + 1];
            let b2 = s[i + 2];
            if (b1 & 0xc0) == 0x80 && (b2 & 0xc0) == 0x80 {
                let cp = (((b0 & 0x0f) as u32) << 12) | (((b1 & 0x3f) as u32) << 6) | (b2 & 0x3f);
                if cp >= 0x800 && !(cp >= 0xd800 && cp <= 0xdfff) { valid_len = 3; }
            }
        } else if b0 >= 0xf0 && b0 <= 0xf4 && i + 3 < s.len {
            let b1 = s[i + 1];
            let b2 = s[i + 2];
            let b3 = s[i + 3];
            if (b1 & 0xc0) == 0x80 && (b2 & 0xc0) == 0x80 && (b3 & 0xc0) == 0x80 {
                let cp = (((b0 & 0x07) as u32) << 18) | (((b1 & 0x3f) as u32) << 12) | (((b2 & 0x3f) as u32) << 6) | (b3 & 0x3f);
                if cp >= 0x10000 && cp <= 0x10ffff { valid_len = 4; }
            }
        }
        if valid_len > 0 {
            out.append(s[i..i + valid_len]);
            i += valid_len;
        } else {
            out.append("\\\\x");
            out.push(hex[(b0 >> 4) & 15]);
            out.push(hex[b0 & 15]);
            i++;
        }
    }
}

fn vts_esc_js_str(out: u8[>..<]&, s: const u8[:]) {
    let hex = "0123456789abcdef";
    for ch in s {
        if ch == '"' { out.append("\\\""); }
        else if ch == 39 { out.append("\\u0027"); }
        else if ch == 92 { out.append("\\\\"); }
        else if ch == '<' { out.append("\\u003c"); }
        else if ch == '>' { out.append("\\u003e"); }
        else if ch == '&' { out.append("\\u0026"); }
        else if ch == '/' { out.append("\\/"); }
        else if ch == 10 { out.append("\\n"); }
        else if ch == 13 { out.append("\\r"); }
        else if ch == 9 { out.append("\\t"); }
        else if ch < 32 {
            out.append("\\u00");
            out.push(hex[ch >> 4]);
            out.push(hex[ch & 15]);
        } else {
            out.push(ch);
        }
    }
}

fn vts_fmt_sec3(out: u8[>..<]&, ms: i64) {
    let m = if ms < 0 { 0 } else { ms };
    format(out, m / 1000, ".");
    format_int(out, m % 1000, 10, 3, '0');
}

fn vts_nginx_ver_num() -> u8[:] {
    // NGINX_VER is e.g. "nginx/1.30.8"; upstream reports "1.30.8"
    for ch, i in NGINX_VER {
        if ch == '/' && i + 1 < NGINX_VER.len { return NGINX_VER[i + 1..]; }
    }
    return NGINX_VER;
}

fn vts_shm_stats(used_node: i64&, used_size: i64&, free_size: i64&) {
    var u = shm_load(vts_shm, VTS_HDR_USED);
    if u < 0 { u = 0; }
    used_node = u;
    used_size = u * vts_shm_stride;
    let total = vts_shm_slots * vts_shm_stride;
    free_size = if total > used_size { total - used_size } else { 0 };
}

fn vts_emit_tq_arrays(out: u8[>..<]&, tq: const i64[:], pos: i64) {
    out.append("{\"times\":[");
    let n = if pos < VTS_TQ_LEN - 1 { pos } else { VTS_TQ_LEN - 1 };
    let start = if n > 0 { (pos - n) & (VTS_TQ_LEN - 1) } else { 0 };
    var first = true;
    for i in n {
        let w = tq[(start + i) & (VTS_TQ_LEN - 1)];
        if w == 0 { continue; }
        if !first { out.push(','); }
        first = false;
        format(out, vts_unpack_tq_time(w));
    }
    out.append("],\"msecs\":[");
    first = true;
    for i in n {
        let w = tq[(start + i) & (VTS_TQ_LEN - 1)];
        if w == 0 { continue; }
        if !first { out.push(','); }
        first = false;
        format(out, vts_unpack_tq_msec(w));
    }
    out.append("]}");
}

fn vts_emit_hist_arrays(out: u8[>..<]&, ms: const i64[:], cnt: const i64[:], n: i64) {
    out.append("{\"msecs\":[");
    for i in n {
        if i > 0 { out.push(','); }
        format(out, ms[i]);
    }
    out.append("],\"counters\":[");
    for i in n {
        if i > 0 { out.push(','); }
        format(out, cnt[i]);
    }
    out.append("]}");
}

// Merge b's time queue into a (keeping the most recent 63 samples within period_ms) for sum_key "*".
fn vts_tq_merge(a_tq: i64[:], a_pos: i64&, b_tq: const i64[:], b_pos: i64, period_ms: i64, now_ms: i64) {
    var all: i64[128] = [0; 128];
    var na: i64 = 0;
    let cutoff = if period_ms > 0 { now_ms - period_ms } else { 0 };
    let la = if a_pos < VTS_TQ_LEN - 1 { a_pos } else { VTS_TQ_LEN - 1 };
    let sa = if la > 0 { (a_pos - la) & (VTS_TQ_LEN - 1) } else { 0 };
    for i in la {
        let w = a_tq[(sa + i) & (VTS_TQ_LEN - 1)];
        if w != 0 && vts_unpack_tq_time(w) > cutoff && na < 128 { all[na] = w; na++; }
    }
    let lb = if b_pos < VTS_TQ_LEN - 1 { b_pos } else { VTS_TQ_LEN - 1 };
    let sb = if lb > 0 { (b_pos - lb) & (VTS_TQ_LEN - 1) } else { 0 };
    for i in lb {
        let w = b_tq[(sb + i) & (VTS_TQ_LEN - 1)];
        if w != 0 && vts_unpack_tq_time(w) > cutoff && na < 128 { all[na] = w; na++; }
    }
    // Simple insertion sort by timestamp ascending
    for i in 1..na {
        let key = all[i];
        let kt = vts_unpack_tq_time(key);
        var j = i - 1;
        while j >= 0 && vts_unpack_tq_time(all[j]) > kt {
            all[j + 1] = all[j];
            j--;
        }
        all[j + 1] = key;
    }
    let keep = if na > VTS_TQ_LEN - 1 { VTS_TQ_LEN - 1 } else { na };
    let skip = na - keep;
    for i in VTS_TQ_LEN { a_tq[i] = 0; }
    for i in keep { a_tq[i] = all[skip + i]; }
    a_pos = keep;
}

// ---- JSON Rendering ----

fn vts_json_main(out: u8[>..<]&) {
    var host: u8[>..] = [];
    hio_hostname(host);
    var un: i64 = 0; var us: i64 = 0; var fs: i64 = 0;
    vts_shm_stats(un, us, fs);
    out.append("\"hostName\":\"");
    vts_esc_json(out, host[..]);
    format(out, "\",\"moduleVersion\":\"", VTS_MODULE_VERSION, "\",\"nginxVersion\":\"", vts_nginx_ver_num(),
           "\",\"loadMsec\":", vts_shm_load_ms, ",\"nowMsec\":", hio_real_ms(),
           ",\"connections\":{\"active\":", st_value(24), ",\"reading\":", st_value(32),
           ",\"writing\":", st_value(40), ",\"waiting\":", st_value(48),
           ",\"accepted\":", st_value(0), ",\"handled\":", st_value(8), ",\"requests\":", st_value(16),
           "},\"sharedZones\":{\"name\":\"");
    vts_esc_json(out, hs(vts_shm_name));
    format(out, "\",\"maxSize\":", vts_shm_size, ",\"usedSize\":", us, ",\"usedNode\":", un, ",\"freeSize\":", fs, "}");
}

fn vts_json_server_node(out: u8[>..<]&, label: const u8[:], snap: VtsSnap&, sc_counts: const i64[:], L: VtsLoc&, now_ms: i64) {
    out.push('"');
    vts_esc_json(out, label);
    format(out, "\":{\"requestCounter\":", snap.req, ",\"inBytes\":", snap.in_b, ",\"outBytes\":", snap.out_b, ",");
    if vts_measure_codes.len > 0 && sc_counts.len >= vts_measure_codes.len + 1 {
        format(out, "\"statusCodes\":{\"other\":", sc_counts[0]);
        for code, i in vts_measure_codes {
            let v = sc_counts[i + 1];
            if v == 0 && vts_measure_all_codes { continue; }
            format(out, ",\"", code, "\":", v);
        }
        out.append("},");
    }
    format(out, "\"responses\":{\"1xx\":", snap.s1xx, ",\"2xx\":", snap.s2xx, ",\"3xx\":", snap.s3xx,
           ",\"4xx\":", snap.s4xx, ",\"5xx\":", snap.s5xx,
           ",\"miss\":", snap.c_miss, ",\"bypass\":", snap.c_bypass, ",\"expired\":", snap.c_expired,
           ",\"stale\":", snap.c_stale, ",\"updating\":", snap.c_updating, ",\"revalidated\":", snap.c_revalidated,
           ",\"hit\":", snap.c_hit, ",\"scarce\":", snap.c_scarce,
           "},\"requestMsecCounter\":", snap.req_ms, ",\"requestMsec\":",
           vts_tq_average(snap.rtq[..], snap.rtq_pos, L.avg_method, L.avg_period, now_ms),
           ",\"requestMsecs\":");
    vts_emit_tq_arrays(out, snap.rtq[..], snap.rtq_pos);
    out.append(",\"requestBuckets\":");
    vts_emit_hist_arrays(out, snap.hreq_ms[..], snap.hreq_cnt[..], snap.hreq_n);
    format(out, ",\"overCounts\":{\"maxIntegerSize\":", VTS_MAX_INT_STR,
           ",\"requestCounter\":0,\"inBytes\":0,\"outBytes\":0,\"1xx\":0,\"2xx\":0,\"3xx\":0,\"4xx\":0,\"5xx\":0",
           ",\"miss\":0,\"bypass\":0,\"expired\":0,\"stale\":0,\"updating\":0,\"revalidated\":0,\"hit\":0,\"scarce\":0,\"requestMsecCounter\":0}}");
}

fn vts_json_upstream_node(out: u8[>..<]&, srv_name: const u8[:], snap: VtsSnap&, has_snap: bool,
                          weight: i64, max_fails: i64, fail_timeout: i64, backup: bool, down: bool,
                          L: VtsLoc&, now_ms: i64) {
    out.append("{\"server\":\"");
    vts_esc_json(out, srv_name);
    if has_snap {
        format(out, "\",\"requestCounter\":", snap.req, ",\"inBytes\":", snap.in_b, ",\"outBytes\":", snap.out_b,
               ",\"responses\":{\"1xx\":", snap.s1xx, ",\"2xx\":", snap.s2xx, ",\"3xx\":", snap.s3xx,
               ",\"4xx\":", snap.s4xx, ",\"5xx\":", snap.s5xx,
               "},\"requestMsecCounter\":", snap.req_ms, ",\"requestMsec\":",
               vts_tq_average(snap.rtq[..], snap.rtq_pos, L.avg_method, L.avg_period, now_ms),
               ",\"requestMsecs\":");
        vts_emit_tq_arrays(out, snap.rtq[..], snap.rtq_pos);
        out.append(",\"requestBuckets\":");
        vts_emit_hist_arrays(out, snap.hreq_ms[..], snap.hreq_cnt[..], snap.hreq_n);
        format(out, ",\"responseMsecCounter\":", snap.up_ms, ",\"responseMsec\":",
               vts_tq_average(snap.utq[..], snap.utq_pos, L.avg_method, L.avg_period, now_ms),
               ",\"responseMsecs\":");
        vts_emit_tq_arrays(out, snap.utq[..], snap.utq_pos);
        out.append(",\"responseBuckets\":");
        vts_emit_hist_arrays(out, snap.hup_ms[..], snap.hup_cnt[..], snap.hup_n);
    } else {
        out.append("\",\"requestCounter\":0,\"inBytes\":0,\"outBytes\":0,\"responses\":{\"1xx\":0,\"2xx\":0,\"3xx\":0,\"4xx\":0,\"5xx\":0},\"requestMsecCounter\":0,\"requestMsec\":0,\"requestMsecs\":{\"times\":[],\"msecs\":[]},\"requestBuckets\":{\"msecs\":[],\"counters\":[]},\"responseMsecCounter\":0,\"responseMsec\":0,\"responseMsecs\":{\"times\":[],\"msecs\":[]},\"responseBuckets\":{\"msecs\":[],\"counters\":[]}");
    }
    format(out, ",\"weight\":", weight, ",\"maxFails\":", max_fails, ",\"failTimeout\":", fail_timeout,
           ",\"backup\":", if backup { "true" } else { "false" },
           ",\"down\":", if down { "true" } else { "false" },
           ",\"overCounts\":{\"maxIntegerSize\":", VTS_MAX_INT_STR,
           ",\"requestCounter\":0,\"inBytes\":0,\"outBytes\":0,\"1xx\":0,\"2xx\":0,\"3xx\":0,\"4xx\":0,\"5xx\":0,\"requestMsecCounter\":0,\"responseMsecCounter\":0}}");
}

fn vts_json_cache_node(out: u8[>..<]&, label: const u8[:], snap: VtsSnap&) {
    out.push('"');
    vts_esc_json(out, label);
    format(out, "\":{\"maxSize\":", snap.c_max, ",\"usedSize\":", snap.c_used,
           ",\"inBytes\":", snap.in_b, ",\"outBytes\":", snap.out_b,
           ",\"responses\":{\"miss\":", snap.c_miss, ",\"bypass\":", snap.c_bypass,
           ",\"expired\":", snap.c_expired, ",\"stale\":", snap.c_stale,
           ",\"updating\":", snap.c_updating, ",\"revalidated\":", snap.c_revalidated,
           ",\"hit\":", snap.c_hit, ",\"scarce\":", snap.c_scarce,
           "},\"overCounts\":{\"maxIntegerSize\":", VTS_MAX_INT_STR,
           ",\"inBytes\":0,\"outBytes\":0,\"miss\":0,\"bypass\":0,\"expired\":0,\"stale\":0,\"updating\":0,\"revalidated\":0,\"hit\":0,\"scarce\":0}}");
}

fn vts_read_sc_array(slot: i64, out: i64[>..<]&) {
    out.clear();
    if vts_shm_cur_sc_n <= 0 { return; }
    let off = vts_slot_off(slot);
    for i in vts_shm_cur_sc_n { out.push(shm_load(vts_shm, off + VSO_STATUS + i * 8)); }
}

fn vts_json_server_zones(out: u8[>..<]&, L: VtsLoc&, now_ms: i64, omit_empty: bool) -> bool {
    let start_len = out.len;
    out.append("\"serverZones\":{");
    var sum = VtsSnap {};
    var sum_sc: i64[>..<] = [];
    for _ in vts_shm_cur_sc_n { sum_sc.push(0); }
    var sc: i64[>..<] = [];
    var snap = VtsSnap {};
    var first = true;
    for s in vts_shm_slots {
        if !vts_read_snap(s, snap) { continue; }
        if snap.group != VTS_GRP_NO { continue; }
        vts_read_sc_array(s, sc);
        if !first { out.push(','); }
        first = false;
        vts_json_server_node(out, snap.key[..], snap, sc[..], L, now_ms);
        sum.req += snap.req;
        sum.in_b += snap.in_b;
        sum.out_b += snap.out_b;
        sum.s1xx += snap.s1xx;
        sum.s2xx += snap.s2xx;
        sum.s3xx += snap.s3xx;
        sum.s4xx += snap.s4xx;
        sum.s5xx += snap.s5xx;
        sum.req_ms += snap.req_ms;
        sum.c_miss += snap.c_miss;
        sum.c_bypass += snap.c_bypass;
        sum.c_expired += snap.c_expired;
        sum.c_stale += snap.c_stale;
        sum.c_updating += snap.c_updating;
        sum.c_revalidated += snap.c_revalidated;
        sum.c_hit += snap.c_hit;
        sum.c_scarce += snap.c_scarce;
        vts_tq_merge(sum.rtq[..], sum.rtq_pos, snap.rtq[..], snap.rtq_pos, L.avg_period, now_ms);
        for k in sc.len { sum_sc[k] += sc[k]; }
    }
    if first && omit_empty {
        out.resize(start_len);
        return false;
    }
    if !first { out.push(','); }
    vts_json_server_node(out, hs(L.sum_key), sum, sum_sc[..], L, now_ms);
    out.push('}');
    return true;
}

fn vts_json_filter_zones(out: u8[>..<]&, L: VtsLoc&, now_ms: i64) -> bool {
    // Collect distinct filter groups
    var groups: u8[..256][>..<] = [];
    var snap = VtsSnap {};
    for s in vts_shm_slots {
        if !vts_read_snap(s, snap) { continue; }
        if snap.group != VTS_GRP_FG { continue; }
        var sep = -1;
        for ch, i in snap.key { if ch == VTS_KEY_SEP { sep = i; break; } }
        if sep <= 0 { continue; }
        let grp = snap.key[..sep];
        var seen = false;
        for g in groups { if g[..] == grp { seen = true; break; } }
        if !seen {
            var gs: u8[..256] = [];
            gs.append(grp);
            groups.push(gs);
        }
    }
    if groups.len == 0 { return false; }
    out.append("\"filterZones\":{");
    var sc: i64[>..<] = [];
    for gi in groups.len {
        if gi > 0 { out.push(','); }
        let grp = groups[gi][..];
        out.push('"');
        vts_esc_json(out, grp);
        out.append("\":{");
        var first = true;
        for s in vts_shm_slots {
            if !vts_read_snap(s, snap) { continue; }
            if snap.group != VTS_GRP_FG { continue; }
            var sep = -1;
            for ch, i in snap.key { if ch == VTS_KEY_SEP { sep = i; break; } }
            if sep <= 0 || sep + 1 >= snap.key.len { continue; }
            if snap.key[..sep] != grp { continue; }
            vts_read_sc_array(s, sc);
            if !first { out.push(','); }
            first = false;
            vts_json_server_node(out, snap.key[sep + 1..], snap, sc[..], L, now_ms);
        }
        out.push('}');
    }
    out.push('}');
    return true;
}

fn vts_json_upstream_zones(out: u8[>..<]&, L: VtsLoc&, now_ms: i64, include_alone: bool) -> bool {
    let start_len = out.len;
    out.append("\"upstreamZones\":{");
    var any_group = false;
    var snap = VtsSnap {};
    var ukey: u8[>..<] = [];

    // Named upstream groups (matching upstream: include all configured peers even if 0 requests)
    for &b in up_blocks {
        if !b.explicit || b.port != 0 { continue; }
        if b.p_n == 0 && b.b_n == 0 { continue; }
        if any_group { out.push(','); }
        any_group = true;
        let gname = hs(b.name);
        out.push('"');
        vts_esc_json(out, gname);
        out.append("\":[");
        var pfirst = true;
        for k in b.p_n {
            let p .= up_peers[b.p_start + k];
            let pname = hs(p.name);
            ukey.clear(); ukey.append(gname); ukey.push(VTS_KEY_SEP); ukey.append(pname);
            let slot = vts_find_slot(VTS_GRP_UG, ukey[..]);
            let has = slot >= 0 && vts_read_snap(slot, snap);
            if !pfirst { out.push(','); }
            pfirst = false;
            vts_json_upstream_node(out, pname, snap, has, p.weight, p.max_fails, p.fail_timeout, false, p.down, L, now_ms);
        }
        for k in b.b_n {
            let p .= up_peers[b.b_start + k];
            let pname = hs(p.name);
            ukey.clear(); ukey.append(gname); ukey.push(VTS_KEY_SEP); ukey.append(pname);
            let slot = vts_find_slot(VTS_GRP_UG, ukey[..]);
            let has = slot >= 0 && vts_read_snap(slot, snap);
            if !pfirst { out.push(','); }
            pfirst = false;
            vts_json_upstream_node(out, pname, snap, has, p.weight, p.max_fails, p.fail_timeout, true, p.down, L, now_ms);
        }
        out.push(']');
    }

    // Standalone upstreams (::nogroups)
    if include_alone {
        var has_ua = false;
        for s in vts_shm_slots {
            if !vts_read_snap(s, snap) { continue; }
            if snap.group != VTS_GRP_UA { continue; }
            if !has_ua {
                if any_group { out.push(','); }
                any_group = true;
                has_ua = true;
                out.append("\"::nogroups\":[");
            } else {
                out.push(',');
            }
            vts_json_upstream_node(out, snap.key[..], snap, true, 0, 0, 0, false, false, L, now_ms);
        }
        if has_ua { out.push(']'); }
    }

    if !any_group {
        out.resize(start_len);
        return false;
    }
    out.push('}');
    return true;
}

fn vts_json_cache_zones(out: u8[>..<]&) -> bool {
    var snap = VtsSnap {};
    var first = true;
    for s in vts_shm_slots {
        if !vts_read_snap(s, snap) { continue; }
        if snap.group != VTS_GRP_CC { continue; }
        if first {
            out.append("\"cacheZones\":{");
            first = false;
        } else {
            out.push(',');
        }
        vts_json_cache_node(out, snap.key[..], snap);
    }
    if first { return false; }
    out.push('}');
    return true;
}

fn vts_render_json(out: u8[>..<]&, L: VtsLoc&) {
    let now_ms = hio_real_ms();
    out.push('{');
    vts_json_main(out);
    out.push(',');
    let _ = vts_json_server_zones(out, L, now_ms, false);

    let fmark = out.len;
    out.push(',');
    if !vts_json_filter_zones(out, L, now_ms) { out.resize(fmark); }

    if L.stats_by_upstream == 1 {
        let umark = out.len;
        out.push(',');
        if !vts_json_upstream_zones(out, L, now_ms, true) { out.resize(umark); }
    }

    let cmark = out.len;
    out.push(',');
    if !vts_json_cache_zones(out) { out.resize(cmark); }
    out.push('}');
}

// ---- Prometheus Rendering (exact vozlt/nginx-module-vts v0.2.7 exposition) ----

fn vts_prom_server_node(out: u8[>..<]&, host_raw: const u8[:], snap: VtsSnap&, sc_counts: const i64[:], L: VtsLoc&, now_ms: i64) {
    var h: u8[>..<] = [];
    vts_esc_prom(h, host_raw);
    format(out, "nginx_vts_server_bytes_total{host=\"", h, "\",direction=\"in\"} ", snap.in_b, "\n");
    format(out, "nginx_vts_server_bytes_total{host=\"", h, "\",direction=\"out\"} ", snap.out_b, "\n");
    format(out, "nginx_vts_server_requests_total{host=\"", h, "\",code=\"1xx\"} ", snap.s1xx, "\n");
    format(out, "nginx_vts_server_requests_total{host=\"", h, "\",code=\"2xx\"} ", snap.s2xx, "\n");
    format(out, "nginx_vts_server_requests_total{host=\"", h, "\",code=\"3xx\"} ", snap.s3xx, "\n");
    format(out, "nginx_vts_server_requests_total{host=\"", h, "\",code=\"4xx\"} ", snap.s4xx, "\n");
    format(out, "nginx_vts_server_requests_total{host=\"", h, "\",code=\"5xx\"} ", snap.s5xx, "\n");
    format(out, "nginx_vts_server_request_seconds_total{host=\"", h, "\"} ");
    vts_fmt_sec3(out, snap.req_ms);
    out.push('\n');
    format(out, "nginx_vts_server_request_seconds{host=\"", h, "\"} ");
    vts_fmt_sec3(out, vts_tq_average(snap.rtq[..], snap.rtq_pos, L.avg_method, L.avg_period, now_ms));
    out.push('\n');

    if vts_measure_codes.len > 0 && sc_counts.len >= vts_measure_codes.len + 1 {
        format(out, "nginx_vts_status_code_requests_total{host=\"", h, "\",code=\"other\"} ", sc_counts[0], "\n");
        for code, i in vts_measure_codes {
            let v = sc_counts[i + 1];
            if v == 0 && vts_measure_all_codes { continue; }
            format(out, "nginx_vts_status_code_requests_total{host=\"", h, "\",code=\"", code, "\"} ", v, "\n");
        }
    }

    if snap.hreq_n > 0 {
        for i in snap.hreq_n {
            format(out, "nginx_vts_server_request_duration_seconds_bucket{host=\"", h, "\",le=\"");
            vts_fmt_sec3(out, snap.hreq_ms[i]);
            format(out, "\"} ", snap.hreq_cnt[i], "\n");
        }
        format(out, "nginx_vts_server_request_duration_seconds_bucket{host=\"", h, "\",le=\"+Inf\"} ", snap.req, "\n");
        format(out, "nginx_vts_server_request_duration_seconds_sum{host=\"", h, "\"} ");
        vts_fmt_sec3(out, snap.req_ms);
        out.push('\n');
        format(out, "nginx_vts_server_request_duration_seconds_count{host=\"", h, "\"} ", snap.req, "\n");
    }

    format(out, "nginx_vts_server_cache_total{host=\"", h, "\",status=\"miss\"} ", snap.c_miss, "\n");
    format(out, "nginx_vts_server_cache_total{host=\"", h, "\",status=\"bypass\"} ", snap.c_bypass, "\n");
    format(out, "nginx_vts_server_cache_total{host=\"", h, "\",status=\"expired\"} ", snap.c_expired, "\n");
    format(out, "nginx_vts_server_cache_total{host=\"", h, "\",status=\"stale\"} ", snap.c_stale, "\n");
    format(out, "nginx_vts_server_cache_total{host=\"", h, "\",status=\"updating\"} ", snap.c_updating, "\n");
    format(out, "nginx_vts_server_cache_total{host=\"", h, "\",status=\"revalidated\"} ", snap.c_revalidated, "\n");
    format(out, "nginx_vts_server_cache_total{host=\"", h, "\",status=\"hit\"} ", snap.c_hit, "\n");
    format(out, "nginx_vts_server_cache_total{host=\"", h, "\",status=\"scarce\"} ", snap.c_scarce, "\n");
}

fn vts_render_prometheus(out: u8[>..<]&, L: VtsLoc&) {
    let now_ms = hio_real_ms();
    var host: u8[>..] = [];
    hio_hostname(host);
    var ehost: u8[>..<] = [];
    vts_esc_prom(ehost, host[..]);
    var ezname: u8[>..<] = [];
    vts_esc_prom(ezname, hs(vts_shm_name));
    var un: i64 = 0; var us: i64 = 0; var fs: i64 = 0;
    vts_shm_stats(un, us, fs);

    out.append("# HELP nginx_vts_info Nginx info\n# TYPE nginx_vts_info gauge\n");
    format(out, "nginx_vts_info{hostname=\"", ehost, "\",module_version=\"", VTS_MODULE_VERSION, "\",version=\"", vts_nginx_ver_num(), "\"} 1\n");
    out.append("# HELP nginx_vts_start_time_seconds Nginx start time\n# TYPE nginx_vts_start_time_seconds gauge\nnginx_vts_start_time_seconds ");
    vts_fmt_sec3(out, vts_shm_load_ms);
    out.push('\n');
    format(out, "# HELP nginx_vts_main_connections Nginx connections\n# TYPE nginx_vts_main_connections gauge\n",
           "nginx_vts_main_connections{status=\"accepted\"} ", st_value(0), "\n",
           "nginx_vts_main_connections{status=\"active\"} ", st_value(24), "\n",
           "nginx_vts_main_connections{status=\"handled\"} ", st_value(8), "\n",
           "nginx_vts_main_connections{status=\"reading\"} ", st_value(32), "\n",
           "nginx_vts_main_connections{status=\"requests\"} ", st_value(16), "\n",
           "nginx_vts_main_connections{status=\"waiting\"} ", st_value(48), "\n",
           "nginx_vts_main_connections{status=\"writing\"} ", st_value(40), "\n",
           "# HELP nginx_vts_main_shm_usage_bytes Shared memory [", ezname, "] info\n",
           "# TYPE nginx_vts_main_shm_usage_bytes gauge\n",
           "nginx_vts_main_shm_usage_bytes{shared=\"max_size\"} ", vts_shm_size, "\n",
           "nginx_vts_main_shm_usage_bytes{shared=\"used_size\"} ", us, "\n",
           "nginx_vts_main_shm_usage_bytes{shared=\"used_node\"} ", un, "\n",
           "nginx_vts_main_shm_usage_bytes{shared=\"free_size\"} ", fs, "\n");

    // serverZones
    out.append("# HELP nginx_vts_server_bytes_total The request/response bytes\n# TYPE nginx_vts_server_bytes_total counter\n");
    out.append("# HELP nginx_vts_server_requests_total The requests counter\n# TYPE nginx_vts_server_requests_total counter\n");
    out.append("# HELP nginx_vts_status_code_requests_total The requests counter by status code \n# TYPE nginx_vts_status_code_requests_total counter\n");
    out.append("# HELP nginx_vts_server_request_seconds_total The request processing time in seconds\n# TYPE nginx_vts_server_request_seconds_total counter\n");
    out.append("# HELP nginx_vts_server_request_seconds The average of request processing times in seconds\n# TYPE nginx_vts_server_request_seconds gauge\n");
    out.append("# HELP nginx_vts_server_request_duration_seconds The histogram of request processing time\n# TYPE nginx_vts_server_request_duration_seconds histogram\n");
    out.append("# HELP nginx_vts_server_cache_total The requests cache counter\n# TYPE nginx_vts_server_cache_total counter\n");

    var sum = VtsSnap {};
    var sum_sc: i64[>..<] = [];
    for _ in vts_shm_cur_sc_n { sum_sc.push(0); }
    var sc: i64[>..<] = [];
    var snap = VtsSnap {};
    for s in vts_shm_slots {
        if !vts_read_snap(s, snap) { continue; }
        if snap.group != VTS_GRP_NO { continue; }
        vts_read_sc_array(s, sc);
        vts_prom_server_node(out, snap.key[..], snap, sc[..], L, now_ms);
        sum.req += snap.req; sum.in_b += snap.in_b; sum.out_b += snap.out_b;
        sum.s1xx += snap.s1xx; sum.s2xx += snap.s2xx; sum.s3xx += snap.s3xx;
        sum.s4xx += snap.s4xx; sum.s5xx += snap.s5xx; sum.req_ms += snap.req_ms;
        sum.c_miss += snap.c_miss; sum.c_bypass += snap.c_bypass; sum.c_expired += snap.c_expired;
        sum.c_stale += snap.c_stale; sum.c_updating += snap.c_updating; sum.c_revalidated += snap.c_revalidated;
        sum.c_hit += snap.c_hit; sum.c_scarce += snap.c_scarce;
        vts_tq_merge(sum.rtq[..], sum.rtq_pos, snap.rtq[..], snap.rtq_pos, L.avg_period, now_ms);
        for k in sc.len { sum_sc[k] += sc[k]; }
    }
    vts_prom_server_node(out, hs(L.sum_key), sum, sum_sc[..], L, now_ms);

    // filterZones
    let f_o = out.len;
    out.append("# HELP nginx_vts_filter_bytes_total The request/response bytes\n# TYPE nginx_vts_filter_bytes_total counter\n");
    out.append("# HELP nginx_vts_filter_requests_total The requests counter\n# TYPE nginx_vts_filter_requests_total counter\n");
    out.append("# HELP nginx_vts_filter_request_seconds_total The request processing time in seconds counter\n# TYPE nginx_vts_filter_request_seconds_total counter\n");
    out.append("# HELP nginx_vts_filter_request_seconds The average of request processing times in seconds\n# TYPE nginx_vts_filter_request_seconds gauge\n");
    out.append("# HELP nginx_vts_filter_request_duration_seconds The histogram of request processing time\n# TYPE nginx_vts_filter_request_duration_seconds histogram\n");
    out.append("# HELP nginx_vts_filter_cache_total The requests cache counter\n# TYPE nginx_vts_filter_cache_total counter\n");
    let f_s = out.len;
    var ef: u8[>..<] = [];
    var efn: u8[>..<] = [];
    for s in vts_shm_slots {
        if !vts_read_snap(s, snap) { continue; }
        if snap.group != VTS_GRP_FG { continue; }
        var sep = -1;
        for ch, i in snap.key { if ch == VTS_KEY_SEP { sep = i; break; } }
        if sep <= 0 || sep + 1 >= snap.key.len { continue; }
        ef.clear(); vts_esc_prom(ef, snap.key[..sep]);
        efn.clear(); vts_esc_prom(efn, snap.key[sep + 1..]);
        format(out, "nginx_vts_filter_bytes_total{filter=\"", ef, "\",filter_name=\"", efn, "\",direction=\"in\"} ", snap.in_b, "\n");
        format(out, "nginx_vts_filter_bytes_total{filter=\"", ef, "\",filter_name=\"", efn, "\",direction=\"out\"} ", snap.out_b, "\n");
        format(out, "nginx_vts_filter_requests_total{filter=\"", ef, "\",filter_name=\"", efn, "\",code=\"1xx\"} ", snap.s1xx, "\n");
        format(out, "nginx_vts_filter_requests_total{filter=\"", ef, "\",filter_name=\"", efn, "\",code=\"2xx\"} ", snap.s2xx, "\n");
        format(out, "nginx_vts_filter_requests_total{filter=\"", ef, "\",filter_name=\"", efn, "\",code=\"3xx\"} ", snap.s3xx, "\n");
        format(out, "nginx_vts_filter_requests_total{filter=\"", ef, "\",filter_name=\"", efn, "\",code=\"4xx\"} ", snap.s4xx, "\n");
        format(out, "nginx_vts_filter_requests_total{filter=\"", ef, "\",filter_name=\"", efn, "\",code=\"5xx\"} ", snap.s5xx, "\n");
        format(out, "nginx_vts_filter_request_seconds_total{filter=\"", ef, "\",filter_name=\"", efn, "\"} ");
        vts_fmt_sec3(out, snap.req_ms); out.push('\n');
        format(out, "nginx_vts_filter_request_seconds{filter=\"", ef, "\",filter_name=\"", efn, "\"} ");
        vts_fmt_sec3(out, vts_tq_average(snap.rtq[..], snap.rtq_pos, L.avg_method, L.avg_period, now_ms)); out.push('\n');
        if snap.hreq_n > 0 {
            for i in snap.hreq_n {
                format(out, "nginx_vts_filter_request_duration_seconds_bucket{filter=\"", ef, "\",filter_name=\"", efn, "\",le=\"");
                vts_fmt_sec3(out, snap.hreq_ms[i]);
                format(out, "\"} ", snap.hreq_cnt[i], "\n");
            }
            format(out, "nginx_vts_filter_request_duration_seconds_bucket{filter=\"", ef, "\",filter_name=\"", efn, "\",le=\"+Inf\"} ", snap.req, "\n");
            format(out, "nginx_vts_filter_request_duration_seconds_sum{filter=\"", ef, "\",filter_name=\"", efn, "\"} ");
            vts_fmt_sec3(out, snap.req_ms); out.push('\n');
            format(out, "nginx_vts_filter_request_duration_seconds_count{filter=\"", ef, "\",filter_name=\"", efn, "\"} ", snap.req, "\n");
        }
        format(out, "nginx_vts_filter_cache_total{filter=\"", ef, "\",filter_name=\"", efn, "\",status=\"miss\"} ", snap.c_miss, "\n");
        format(out, "nginx_vts_filter_cache_total{filter=\"", ef, "\",filter_name=\"", efn, "\",status=\"bypass\"} ", snap.c_bypass, "\n");
        format(out, "nginx_vts_filter_cache_total{filter=\"", ef, "\",filter_name=\"", efn, "\",status=\"expired\"} ", snap.c_expired, "\n");
        format(out, "nginx_vts_filter_cache_total{filter=\"", ef, "\",filter_name=\"", efn, "\",status=\"stale\"} ", snap.c_stale, "\n");
        format(out, "nginx_vts_filter_cache_total{filter=\"", ef, "\",filter_name=\"", efn, "\",status=\"updating\"} ", snap.c_updating, "\n");
        format(out, "nginx_vts_filter_cache_total{filter=\"", ef, "\",filter_name=\"", efn, "\",status=\"revalidated\"} ", snap.c_revalidated, "\n");
        format(out, "nginx_vts_filter_cache_total{filter=\"", ef, "\",filter_name=\"", efn, "\",status=\"hit\"} ", snap.c_hit, "\n");
        format(out, "nginx_vts_filter_cache_total{filter=\"", ef, "\",filter_name=\"", efn, "\",status=\"scarce\"} ", snap.c_scarce, "\n");
    }
    if out.len == f_s { out.resize(f_o); }

    // upstreamZones
    if L.stats_by_upstream == 1 {
        let u_o = out.len;
        out.append("# HELP nginx_vts_upstream_bytes_total The request/response bytes\n# TYPE nginx_vts_upstream_bytes_total counter\n");
        out.append("# HELP nginx_vts_upstream_requests_total The upstream requests counter\n# TYPE nginx_vts_upstream_requests_total counter\n");
        out.append("# HELP nginx_vts_upstream_request_seconds_total The request Processing time including upstream in seconds\n# TYPE nginx_vts_upstream_request_seconds_total counter\n");
        out.append("# HELP nginx_vts_upstream_request_seconds The average of request processing times including upstream in seconds\n# TYPE nginx_vts_upstream_request_seconds gauge\n");
        out.append("# HELP nginx_vts_upstream_response_seconds_total The only upstream response processing time in seconds\n# TYPE nginx_vts_upstream_response_seconds_total counter\n");
        out.append("# HELP nginx_vts_upstream_response_seconds The average of only upstream response processing times in seconds\n# TYPE nginx_vts_upstream_response_seconds gauge\n");
        out.append("# HELP nginx_vts_upstream_request_duration_seconds The histogram of request processing time including upstream\n# TYPE nginx_vts_upstream_request_duration_seconds histogram\n");
        out.append("# HELP nginx_vts_upstream_response_duration_seconds The histogram of only upstream response processing time\n# TYPE nginx_vts_upstream_response_duration_seconds histogram\n");
        let u_s = out.len;
        var eu: u8[>..<] = [];
        var eb: u8[>..<] = [];
        for s in vts_shm_slots {
            if !vts_read_snap(s, snap) { continue; }
            if snap.group != VTS_GRP_UG && snap.group != VTS_GRP_UA { continue; }
            eu.clear(); eb.clear();
            if snap.group == VTS_GRP_UA {
                eu.append("::nogroups");
                vts_esc_prom(eb, snap.key[..]);
            } else {
                var sep = -1;
                for ch, i in snap.key { if ch == VTS_KEY_SEP { sep = i; break; } }
                if sep <= 0 || sep + 1 >= snap.key.len { continue; }
                vts_esc_prom(eu, snap.key[..sep]);
                vts_esc_prom(eb, snap.key[sep + 1..]);
            }
            format(out, "nginx_vts_upstream_bytes_total{upstream=\"", eu, "\",backend=\"", eb, "\",direction=\"in\"} ", snap.in_b, "\n");
            format(out, "nginx_vts_upstream_bytes_total{upstream=\"", eu, "\",backend=\"", eb, "\",direction=\"out\"} ", snap.out_b, "\n");
            format(out, "nginx_vts_upstream_requests_total{upstream=\"", eu, "\",backend=\"", eb, "\",code=\"1xx\"} ", snap.s1xx, "\n");
            format(out, "nginx_vts_upstream_requests_total{upstream=\"", eu, "\",backend=\"", eb, "\",code=\"2xx\"} ", snap.s2xx, "\n");
            format(out, "nginx_vts_upstream_requests_total{upstream=\"", eu, "\",backend=\"", eb, "\",code=\"3xx\"} ", snap.s3xx, "\n");
            format(out, "nginx_vts_upstream_requests_total{upstream=\"", eu, "\",backend=\"", eb, "\",code=\"4xx\"} ", snap.s4xx, "\n");
            format(out, "nginx_vts_upstream_requests_total{upstream=\"", eu, "\",backend=\"", eb, "\",code=\"5xx\"} ", snap.s5xx, "\n");
            format(out, "nginx_vts_upstream_request_seconds_total{upstream=\"", eu, "\",backend=\"", eb, "\"} ");
            vts_fmt_sec3(out, snap.req_ms); out.push('\n');
            format(out, "nginx_vts_upstream_request_seconds{upstream=\"", eu, "\",backend=\"", eb, "\"} ");
            vts_fmt_sec3(out, vts_tq_average(snap.rtq[..], snap.rtq_pos, L.avg_method, L.avg_period, now_ms)); out.push('\n');
            format(out, "nginx_vts_upstream_response_seconds_total{upstream=\"", eu, "\",backend=\"", eb, "\"} ");
            vts_fmt_sec3(out, snap.up_ms); out.push('\n');
            format(out, "nginx_vts_upstream_response_seconds{upstream=\"", eu, "\",backend=\"", eb, "\"} ");
            vts_fmt_sec3(out, vts_tq_average(snap.utq[..], snap.utq_pos, L.avg_method, L.avg_period, now_ms)); out.push('\n');
            if snap.hreq_n > 0 {
                for i in snap.hreq_n {
                    format(out, "nginx_vts_upstream_request_duration_seconds_bucket{upstream=\"", eu, "\",backend=\"", eb, "\",le=\"");
                    vts_fmt_sec3(out, snap.hreq_ms[i]);
                    format(out, "\"} ", snap.hreq_cnt[i], "\n");
                }
                format(out, "nginx_vts_upstream_request_duration_seconds_bucket{upstream=\"", eu, "\",backend=\"", eb, "\",le=\"+Inf\"} ", snap.req, "\n");
                format(out, "nginx_vts_upstream_request_duration_seconds_sum{upstream=\"", eu, "\",backend=\"", eb, "\"} ");
                vts_fmt_sec3(out, snap.req_ms); out.push('\n');
                format(out, "nginx_vts_upstream_request_duration_seconds_count{upstream=\"", eu, "\",backend=\"", eb, "\"} ", snap.req, "\n");
            }
            if snap.hup_n > 0 {
                for i in snap.hup_n {
                    format(out, "nginx_vts_upstream_response_duration_seconds_bucket{upstream=\"", eu, "\",backend=\"", eb, "\",le=\"");
                    vts_fmt_sec3(out, snap.hup_ms[i]);
                    format(out, "\"} ", snap.hup_cnt[i], "\n");
                }
                format(out, "nginx_vts_upstream_response_duration_seconds_bucket{upstream=\"", eu, "\",backend=\"", eb, "\",le=\"+Inf\"} ", snap.req, "\n");
                format(out, "nginx_vts_upstream_response_duration_seconds_sum{upstream=\"", eu, "\",backend=\"", eb, "\"} ");
                vts_fmt_sec3(out, snap.up_ms); out.push('\n');
                format(out, "nginx_vts_upstream_response_duration_seconds_count{upstream=\"", eu, "\",backend=\"", eb, "\"} ", snap.req, "\n");
            }
        }
        if out.len == u_s { out.resize(u_o); }
    }

    // cacheZones
    let c_o = out.len;
    out.append("# HELP nginx_vts_cache_usage_bytes THe cache zones info\n# TYPE nginx_vts_cache_usage_bytes gauge\n");
    out.append("# HELP nginx_vts_cache_bytes_total The cache zones request/response bytes\n# TYPE nginx_vts_cache_bytes_total counter\n");
    out.append("# HELP nginx_vts_cache_requests_total The cache requests counter\n# TYPE nginx_vts_cache_requests_total counter\n");
    let c_s = out.len;
    var ec: u8[>..<] = [];
    for s in vts_shm_slots {
        if !vts_read_snap(s, snap) { continue; }
        if snap.group != VTS_GRP_CC { continue; }
        ec.clear(); vts_esc_prom(ec, snap.key[..]);
        format(out, "nginx_vts_cache_usage_bytes{cache_zone=\"", ec, "\",cache_size=\"max\"} ", snap.c_max, "\n");
        format(out, "nginx_vts_cache_usage_bytes{cache_zone=\"", ec, "\",cache_size=\"used\"} ", snap.c_used, "\n");
        format(out, "nginx_vts_cache_bytes_total{cache_zone=\"", ec, "\",direction=\"in\"} ", snap.in_b, "\n");
        format(out, "nginx_vts_cache_bytes_total{cache_zone=\"", ec, "\",direction=\"out\"} ", snap.out_b, "\n");
        format(out, "nginx_vts_cache_requests_total{cache_zone=\"", ec, "\",status=\"miss\"} ", snap.c_miss, "\n");
        format(out, "nginx_vts_cache_requests_total{cache_zone=\"", ec, "\",status=\"bypass\"} ", snap.c_bypass, "\n");
        format(out, "nginx_vts_cache_requests_total{cache_zone=\"", ec, "\",status=\"expired\"} ", snap.c_expired, "\n");
        format(out, "nginx_vts_cache_requests_total{cache_zone=\"", ec, "\",status=\"stale\"} ", snap.c_stale, "\n");
        format(out, "nginx_vts_cache_requests_total{cache_zone=\"", ec, "\",status=\"updating\"} ", snap.c_updating, "\n");
        format(out, "nginx_vts_cache_requests_total{cache_zone=\"", ec, "\",status=\"revalidated\"} ", snap.c_revalidated, "\n");
        format(out, "nginx_vts_cache_requests_total{cache_zone=\"", ec, "\",status=\"hit\"} ", snap.c_hit, "\n");
        format(out, "nginx_vts_cache_requests_total{cache_zone=\"", ec, "\",status=\"scarce\"} ", snap.c_scarce, "\n");
    }
    if out.len == c_s { out.resize(c_o); }
}

// ---- HTML Dashboard ----

fn vts_render_html(out: u8[>..<]&, base_uri: const u8[:]) {
    var b = base_uri;
    while b.len > 0 && b[b.len - 1] == '/' { b = b[..b.len - 1]; }
    out.append("<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>nginx vhost traffic status monitor</title>");
    out.append("<style>body{font-family:system-ui,sans-serif;margin:20px;color:#222}h1{font-size:20px}h2{font-size:16px;margin-top:24px}table{border-collapse:collapse;width:100%;font-size:13px}th,td{border:1px solid #ddd;padding:6px 8px;text-align:right}th:first-child,td:first-child{text-align:left}th{background:#f4f4f4}</style>");
    out.append("</head><body><h1>nginx vhost traffic status monitor</h1><div id=\"vts\">Loading...</div><script>");
    out.append("const url=\"");
    vts_esc_js_str(out, b);
    out.append("\\/format\\/json\";");
    out.append("function el(t,txt){const e=document.createElement(t);if(txt!==undefined)e.textContent=String(txt);return e;}");
    out.append("function tbl(cols,rows){const t=el('table'),th=el('thead'),hr=el('tr'),tb=el('tbody');for(const c of cols)hr.appendChild(el('th',c));th.appendChild(hr);t.appendChild(th);for(const r of rows){const tr=el('tr');for(const v of r)tr.appendChild(el('td',v));tb.appendChild(tr);}t.appendChild(tb);return t;}");
    out.append("async function load(){const root=document.getElementById('vts');try{const d=await(await fetch(url)).json();const frag=document.createDocumentFragment();");
    out.append("frag.appendChild(el('h2','Server main'));frag.appendChild(tbl(['Host','Version','Active','Reading','Writing','Waiting','Accepted','Handled','Requests'],[[d.hostName,d.nginxVersion,d.connections.active,d.connections.reading,d.connections.writing,d.connections.waiting,d.connections.accepted,d.connections.handled,d.connections.requests]]));");
    out.append("if(d.serverZones){frag.appendChild(el('h2','Server zones'));frag.appendChild(tbl(['Zone','Requests','1xx','2xx','3xx','4xx','5xx','In','Out','Avg ms'],Object.entries(d.serverZones).map(([k,v])=>[k,v.requestCounter,v.responses['1xx'],v.responses['2xx'],v.responses['3xx'],v.responses['4xx'],v.responses['5xx'],v.inBytes,v.outBytes,v.requestMsec])));} ");
    out.append("if(d.filterZones){frag.appendChild(el('h2','Filter zones'));for(const[g,m]of Object.entries(d.filterZones)){frag.appendChild(el('h3',g));frag.appendChild(tbl(['Name','Requests','2xx','4xx','5xx','In','Out'],Object.entries(m).map(([k,v])=>[k,v.requestCounter,v.responses['2xx'],v.responses['4xx'],v.responses['5xx'],v.inBytes,v.outBytes])));}}");
    out.append("if(d.upstreamZones){frag.appendChild(el('h2','Upstream zones'));for(const[g,arr]of Object.entries(d.upstreamZones)){frag.appendChild(el('h3',g));frag.appendChild(tbl(['Server','Requests','2xx','5xx','In','Out','Resp ms'],arr.map(v=>[v.server,v.requestCounter,v.responses['2xx'],v.responses['5xx'],v.inBytes,v.outBytes,v.responseMsec])));}}");
    out.append("if(d.cacheZones){frag.appendChild(el('h2','Cache zones'));frag.appendChild(tbl(['Zone','Max','Used','Hit','Miss','Bypass','Expired','Stale'],Object.entries(d.cacheZones).map(([k,v])=>[k,v.maxSize,v.usedSize,v.responses.hit,v.responses.miss,v.responses.bypass,v.responses.expired,v.responses.stale])));} ");
    out.append("root.replaceChildren(frag);}catch(e){root.textContent='Error: '+e;}}load();setInterval(load,2000);");
    out.append("</script></body></html>");
}

// ---- /status/control Handler ----

fn vts_control_reply(out: u8[>..<]&, ok: bool, cmd_s: const u8[:], grp_s: const u8[:], zone_s: const u8[:], cnt: i64) {
    format(out, "{\"processingReturn\":", if ok { "true" } else { "false" },
           ",\"processingCommandString\":\"");
    vts_esc_json(out, cmd_s);
    out.append("\",\"processingGroupString\":\"");
    vts_esc_json(out, grp_s);
    out.append("\",\"processingZoneString\":\"");
    vts_esc_json(out, zone_s);
    format(out, "\",\"processingCounts\":", cnt, "}");
}

fn vts_handle_control(r: Req&, L: VtsLoc&, out: u8[>..<]&) {
    let args = rq_s(r, r.args);
    var cs: i64 = 0; var ce: i64 = 0;
    var gs: i64 = 0; var ge: i64 = 0;
    var zs: i64 = 0; var ze: i64 = 0;
    let has_cmd = hv_arg(args, "cmd", cs, ce);
    let has_grp = hv_arg(args, "group", gs, ge);
    let has_zone = hv_arg(args, "zone", zs, ze);
    let cmd_s = if has_cmd { args[cs..ce] } else { "" };
    let grp_s = if has_grp { args[gs..ge] } else { "" };
    let zone_s = if has_zone { args[zs..ze] } else { "" };

    var cmd: i64 = 0; // 1 status, 2 delete, 3 reset
    if cmd_s == "status" { cmd = 1; }
    else if cmd_s == "delete" { cmd = 2; }
    else if cmd_s == "reset" { cmd = 3; }

    var grp: i64 = -2; // -1 all, 0..4 specific group
    if grp_s == "*" || lower_eq(grp_s, "%2a") { grp = -1; }
    else if grp_s.len > 0 { grp = vts_parse_group_str(grp_s); }

    if grp == -2 || (grp != -1 && !has_zone) { cmd = 0; }
    if cmd == 0 {
        vts_control_reply(out, false, cmd_s, grp_s, zone_s, 0);
        return;
    }

    var zdec: u8[>..<] = [];
    if has_zone { vts_decode_zone_arg(zone_s, zdec); }
    let range = if grp == -1 { 1 } // ALL
        else if zdec.len == 0 { 0 } // NONE
        else if zdec.len == 1 && zdec[0] == '*' { 2 } // GROUP
        else { 3 }; // ZONE

    if cmd == 1 {
        // STATUS
        let now_ms = hio_real_ms();
        if range == 1 {
            vts_render_json(out, L);
            return;
        }
        if range == 2 {
            out.push('{');
            var ok = false;
            if grp == VTS_GRP_NO { ok = vts_json_server_zones(out, L, now_ms, true); }
            else if grp == VTS_GRP_FG { ok = vts_json_filter_zones(out, L, now_ms); }
            else if grp == VTS_GRP_UG { ok = vts_json_upstream_zones(out, L, now_ms, true); }
            else if grp == VTS_GRP_CC { ok = vts_json_cache_zones(out); }
            else if grp == VTS_GRP_UA {
                var snap = VtsSnap {};
                var first = true;
                for s in vts_shm_slots {
                    if !vts_read_snap(s, snap) { continue; }
                    if snap.group != VTS_GRP_UA { continue; }
                    if first { out.append("\"::nogroups\":["); first = false; ok = true; }
                    else { out.push(','); }
                    vts_json_upstream_node(out, snap.key[..], snap, true, 0, 0, 0, false, false, L, now_ms);
                }
                if ok { out.push(']'); }
            }
            out.push('}');
            return;
        }
        if range == 3 {
            if grp == VTS_GRP_NO && lower_eq(zdec[..], "::main") {
                out.push('{');
                vts_json_main(out);
                out.push('}');
                return;
            }
            let slot = vts_find_slot(grp, zdec[..]);
            if slot < 0 { out.append("{}"); return; }
            var snap = VtsSnap {};
            if !vts_read_snap(slot, snap) { out.append("{}"); return; }
            var sc: i64[>..<] = [];
            vts_read_sc_array(slot, sc);
            if grp == VTS_GRP_NO {
                out.push('{');
                vts_json_server_node(out, snap.key[..], snap, sc[..], L, now_ms);
                out.push('}');
            } else if grp == VTS_GRP_FG {
                var sep = -1;
                for ch, i in snap.key { if ch == VTS_KEY_SEP { sep = i; break; } }
                let lbl = if sep >= 0 && sep + 1 < snap.key.len { snap.key[sep + 1..] } else { snap.key[..] };
                out.push('{');
                vts_json_server_node(out, lbl, snap, sc[..], L, now_ms);
                out.push('}');
            } else if grp == VTS_GRP_CC {
                out.push('{');
                vts_json_cache_node(out, snap.key[..], snap);
                out.push('}');
            } else if grp == VTS_GRP_UG || grp == VTS_GRP_UA {
                var wt: i64 = 0; var mf: i64 = 0; var ft: i64 = 0; var bk = false; var dn = false;
                let _ = vts_lookup_upstream_peer(grp, zdec[..], wt, mf, ft, bk, dn);
                var srv = snap.key[..];
                if grp == VTS_GRP_UG {
                    for ch, i in snap.key { if ch == VTS_KEY_SEP && i + 1 < snap.key.len { srv = snap.key[i + 1..]; break; } }
                }
                vts_json_upstream_node(out, srv, snap, true, wt, mf, ft, bk, dn, L, now_ms);
            }
            return;
        }
        out.append("{}");
        return;
    }

    // DELETE (cmd == 2) or RESET (cmd == 3)
    var cnt: i64 = 0;
    if range == 1 {
        for s in vts_shm_slots {
            if shm_load(vts_shm, vts_slot_off(s) + VSO_STATE) != VTS_ST_LIVE { continue; }
            if cmd == 2 { if vts_delete_slot(s) { cnt++; } }
            else { if vts_reset_slot(s) { cnt++; } }
        }
    } else if range == 2 {
        for s in vts_shm_slots {
            let off = vts_slot_off(s);
            if shm_load(vts_shm, off + VSO_STATE) != VTS_ST_LIVE { continue; }
            if (shm_load(vts_shm, off + VSO_META) & 0xff) != grp { continue; }
            if cmd == 2 { if vts_delete_slot(s) { cnt++; } }
            else { if vts_reset_slot(s) { cnt++; } }
        }
    } else if range == 3 {
        let slot = vts_find_slot(grp, zdec[..]);
        if slot >= 0 {
            if cmd == 2 { if vts_delete_slot(slot) { cnt++; } }
            else { if vts_reset_slot(slot) { cnt++; } }
        }
    }
    vts_control_reply(out, true, cmd_s, grp_s, zone_s, cnt);
}

// ---- Content Handler Entry Point ----

fn vts_ends_with_ci(s: const u8[:], suf: const u8[:]) -> bool {
    if s.len < suf.len { return false; }
    return lower_eq(s[s.len - suf.len..], suf);
}

fn vts_content(r: Req&, handler: i64) -> i64 {
    if handler != VTS_HH_DISPLAY { return RC_DECLINED; }
    if !vts_enable || vts_shm < 0 { return 501; }
    if (r.method & (M_GET | M_HEAD)) == 0 { return 405; }
    let drc = hn_discard_body(r);
    if drc != 0 { return drc; }
    vts_wb_flush_all();

    if r.loc < 0 || r.loc >= vts_locs.len { return 500; }
    let L .= vts_locs[r.loc];
    let uri = rq_s(r, r.uri);
    var body: u8[>..<] = [];

    // Check for /control suffix (matching upstream display.c:57-63)
    var second_slash = false;
    var first_sl = -1;
    for ch, i in uri {
        if ch == '/' {
            if first_sl < 0 { first_sl = i; } else { second_slash = true; break; }
        }
    }
    if second_slash && vts_ends_with_ci(uri, "/control") {
        vts_handle_control(r, L, body);
        if body.len == 0 { body.append("{}"); }
        r.o_status = 200;
        r.o_clen = body.len;
        r.o_ctype = rq_add(r, "application/json");
        var done = false;
        let rc = hm_send_header(r, done);
        if done { return rc; }
        ho_buf.append(body[..]);
        return RC_OK;
    }

    // Parse optional /format/<type> in URI
    var fmt = VTS_FMT_NONE;
    var base_uri = uri;
    if uri.len >= 12 {
        for i in uri.len - 8 + 1 {
            if lower_eq(uri[i..i + 8], "/format/") {
                let tail = uri[i + 8..];
                if tail.len >= 5 && lower_eq(tail[..5], "jsonp") {
                    fmt = VTS_FMT_JSONP; base_uri = uri[..i]; break;
                } else if tail.len >= 4 && lower_eq(tail[..4], "json") {
                    fmt = VTS_FMT_JSON; base_uri = uri[..i]; break;
                } else if tail.len >= 4 && lower_eq(tail[..4], "html") {
                    fmt = VTS_FMT_HTML; base_uri = uri[..i]; break;
                } else if tail.len >= 10 && lower_eq(tail[..10], "prometheus") {
                    fmt = VTS_FMT_PROMETHEUS; base_uri = uri[..i]; break;
                }
            }
        }
    }
    if fmt == VTS_FMT_NONE { fmt = L.format; }

    var ctype = "application/json";
    if fmt == VTS_FMT_JSON {
        ctype = "application/json";
        vts_render_json(body, L);
        if body.len == 0 { body.append("{}"); }
    } else if fmt == VTS_FMT_JSONP {
        ctype = "application/javascript";
        body.append(hs(L.jsonp));
        body.push('(');
        vts_render_json(body, L);
        body.push(')');
    } else if fmt == VTS_FMT_PROMETHEUS {
        ctype = "text/plain";
        vts_render_prometheus(body, L);
        if body.len == 0 { body.push('#'); }
    } else {
        ctype = "text/html";
        vts_render_html(body, base_uri);
    }

    r.o_status = 200;
    r.o_clen = body.len;
    r.o_ctype = rq_add(r, ctype);
    var done = false;
    let rc = hm_send_header(r, done);
    if done { return rc; }
    ho_buf.append(body[..]);
    return RC_OK;
}
