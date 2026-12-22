// Copyright 2026 The naati-mod-vts Authors
// SPDX-License-Identifier: Apache-2.0
// Request, filter, upstream, and cache accounting in NGX_HTTP_LOG_PHASE for naati-mod-vts.
import std;
import core.sys;
import http.hsys;
import http.hreq;
import http.htime;
import http.hstate;
import http.hvar;
import conf.http_conf;
import conf.http_upstream;
import conf.http_cache;
import conf.http_limit;
import upstream.uengine;
import upstream.ucache;
import ext.vts.vts_conf;
import ext.vts.vts_shm;

// Zero-copy server zone key slice (no heap allocation on hot path).
fn vts_server_name_slice(r: Req&) -> u8[:] {
    let li = r.loc;
    if li >= 0 && li < vts_locs.len {
        let L .= vts_locs[li];
        if L.filter == 1 && L.filter_host == 1 && r.host.len > 0 {
            return rq_s(r, r.host);
        }
    }
    if r.srv >= 0 && r.srv < hc_srvs.len && hc_srvs[r.srv].name.len > 0 {
        return hs(hc_srvs[r.srv].name);
    }
    return "_";
}

fn vts_find_server_name(r: Req&, out: u8[>..<]&) {
    out.clear();
    out.append(vts_server_name_slice(r));
}

fn vts_is_ignored_status(mask: u32, status: i64) -> bool {
    if (mask & VTS_IGN_1XX) != 0 && status >= 100 && status < 200 { return true; }
    if (mask & VTS_IGN_2XX) != 0 && status >= 200 && status < 300 { return true; }
    if (mask & VTS_IGN_3XX) != 0 && status >= 300 && status < 400 { return true; }
    if (mask & VTS_IGN_4XX) != 0 && status >= 400 && status < 500 { return true; }
    if (mask & VTS_IGN_5XX) != 0 && status >= 500 && status < 600 { return true; }
    return false;
}

// Returns 0 for "other", or 1..vts_measure_codes.len for a matched code, or -1 if disabled.
fn vts_status_code_slot(status: i64) -> i64 {
    if vts_measure_codes.len == 0 { return -1; }
    if vts_measure_all_codes {
        if status >= 100 && status < 600 { return status - 99; }
        return 0;
    }
    var lo: i64 = 0;
    var hi: i64 = vts_measure_codes.len - 1;
    while lo <= hi {
        let mid = lo + (hi - lo) / 2;
        let v = vts_measure_codes[mid];
        if v == status { return mid + 1; }
        if v < status { lo = mid + 1; } else { hi = mid - 1; }
    }
    return 0;
}

fn vts_update_common(off: i64, status: i64, in_bytes: i64, out_bytes: i64, req_ms: i64, now_ms: i64, cache_st: i64, sc_slot: i64) {
    vts_shm_store(vts_shm, off + VSO_LAST_MS, now_ms);
    shm_add(vts_shm, off + VSO_REQ, 1);
    if in_bytes > 0 { shm_add(vts_shm, off + VSO_IN, in_bytes); }
    if out_bytes > 0 { shm_add(vts_shm, off + VSO_OUT, out_bytes); }

    if status < 200 { shm_add(vts_shm, off + VSO_1XX, 1); }
    else if status < 300 { shm_add(vts_shm, off + VSO_2XX, 1); }
    else if status < 400 { shm_add(vts_shm, off + VSO_3XX, 1); }
    else if status < 500 { shm_add(vts_shm, off + VSO_4XX, 1); }
    else { shm_add(vts_shm, off + VSO_5XX, 1); }

    if sc_slot >= 0 && sc_slot < vts_shm_cur_sc_n {
        shm_add(vts_shm, off + VSO_STATUS + sc_slot * 8, 1);
    }

    if req_ms > 0 { shm_add(vts_shm, off + VSO_REQ_MS, req_ms); }
    vts_tq_push(off + VSO_RTQ_POS, off + VSO_RTQ, now_ms, req_ms);

    let hn = shm_load(vts_shm, off + VSO_HREQ_N);
    for bi in hn {
        if bi >= VTS_BUCKET_MAX { break; }
        if req_ms <= shm_load(vts_shm, off + VSO_HREQ_MS + bi * 8) {
            shm_add(vts_shm, off + VSO_HREQ_CNT + bi * 8, 1);
        }
    }

    if cache_st == CS_MISS { shm_add(vts_shm, off + VSO_CMISS, 1); }
    else if cache_st == CS_BYPASS { shm_add(vts_shm, off + VSO_CBYP, 1); }
    else if cache_st == CS_EXPIRED { shm_add(vts_shm, off + VSO_CEXP, 1); }
    else if cache_st == CS_STALE { shm_add(vts_shm, off + VSO_CSTALE, 1); }
    else if cache_st == CS_UPDATING { shm_add(vts_shm, off + VSO_CUPD, 1); }
    else if cache_st == CS_REVALIDATED { shm_add(vts_shm, off + VSO_CREV, 1); }
    else if cache_st == CS_HIT { shm_add(vts_shm, off + VSO_CHIT, 1); }
    else if cache_st == CS_SCARCE { shm_add(vts_shm, off + VSO_CSCARCE, 1); }
}

fn vts_wb_record(slot: i64, ci: i64, epoch: i64, status: i64, in_bytes: i64, out_bytes: i64, req_ms: i64, now_ms: i64, cache_st: i64) {
    let wi = slot & 15;
    if vts_wb[wi].req > 0 && (vts_wb[wi].slot != slot || vts_wb[wi].epoch != epoch || vts_wb[wi].tq_n >= VTS_WB_TQ_MAX) {
        vts_wb_flush_one(wi);
    }
    var e .= vts_wb[wi];
    if e.req == 0 {
        e.slot = slot;
        e.epoch = epoch;
        e.hn = vts_wcache[ci].hreq_n;
        e.last_ms = now_ms;
    } else if now_ms > e.last_ms {
        e.last_ms = now_ms;
    }
    e.req++;
    if in_bytes > 0 { e.in_b += in_bytes; }
    if out_bytes > 0 { e.out_b += out_bytes; }
    if status < 200 { e.s1++; }
    else if status < 300 { e.s2++; }
    else if status < 400 { e.s3++; }
    else if status < 500 { e.s4++; }
    else { e.s5++; }
    if req_ms > 0 { e.req_ms += req_ms; }
    let cw .= vts_wcache[ci];
    for bi in cw.hreq_n {
        if req_ms <= cw.hreq_ms[bi] { e.hcnt[bi]++; }
    }
    e.tq_w[e.tq_n] = vts_pack_tq(now_ms, req_ms);
    e.tq_n++;
    if cache_st != 0 {
        if cache_st == CS_MISS { e.c_miss++; }
        else if cache_st == CS_BYPASS { e.c_bypass++; }
        else if cache_st == CS_EXPIRED { e.c_exp++; }
        else if cache_st == CS_STALE { e.c_stale++; }
        else if cache_st == CS_UPDATING { e.c_upd++; }
        else if cache_st == CS_REVALIDATED { e.c_rev++; }
        else if cache_st == CS_HIT { e.c_hit++; }
        else if cache_st == CS_SCARCE { e.c_scarce++; }
    }
    vts_wb_dirty = true;
}

fn vts_add_node(r: Req&, group: i64, key: const u8[:], status: i64, in_bytes: i64, out_bytes: i64, req_ms: i64, now_ms: i64, cache_st: i64, sc_slot: i64, up_ms: i64, is_up: bool, cmax: i64, cused: i64, is_cache: bool) {
    if key.len == 0 { return; }
    // Fast write-combining path when slot is already cached and no immediate-visibility features apply.
    if !is_up && !is_cache && sc_slot < 0 && vts_limit_rules.len == 0 {
        var ci: i64 = -1;
        var epoch: i64 = -1;
        let slot = vts_find_slot_ex(group, key, ci, epoch);
        if slot >= 0 && ci >= 0 {
            vts_wb_record(slot, ci, epoch, status, in_bytes, out_bytes, req_ms, now_ms, cache_st);
            return;
        }
    }
    var created = false;
    let slot = vts_get_or_create_slot(group, key, r.loc, created);
    if slot < 0 { return; }
    let off = vts_slot_off(slot);
    vts_update_common(off, status, in_bytes, out_bytes, req_ms, now_ms, cache_st, sc_slot);
    if is_up {
        if up_ms > 0 { shm_add(vts_shm, off + VSO_UP_MS, up_ms); }
        vts_tq_push(off + VSO_UTQ_POS, off + VSO_UTQ, now_ms, up_ms);
        let uhn = shm_load(vts_shm, off + VSO_HUP_N);
        for bi in uhn {
            if bi >= VTS_BUCKET_MAX { break; }
            if up_ms <= shm_load(vts_shm, off + VSO_HUP_MS + bi * 8) {
                shm_add(vts_shm, off + VSO_HUP_CNT + bi * 8, 1);
            }
        }
    }
    if is_cache {
        if cmax > 0 { vts_shm_store(vts_shm, off + VSO_CMAX, cmax); }
        vts_shm_store(vts_shm, off + VSO_CUSED, cused);
    }
}

fn vts_eval_filter_rules(r: Req&, owner_loc: i64, status: i64, in_b: i64, out_b: i64, req_ms: i64, now_ms: i64, cache_st: i64, sc_slot: i64) {
    var fkey: u8[>..<] = [];
    var fname: u8[>..<] = [];
    var full: u8[>..<] = [];
    for rule in vts_filter_rules {
        if rule.loc != owner_loc { continue; }
        fkey.clear();
        http_eval_cv(r, rule.key_cv, fkey);
        if fkey.len == 0 { continue; }
        fname.clear();
        if rule.has_name { http_eval_cv(r, rule.name_cv, fname); }
        if fname.len == 0 {
            vts_add_node(r, VTS_GRP_NO, fkey[..], status, in_b, out_b, req_ms, now_ms, cache_st, sc_slot, 0, false, 0, 0, false);
        } else {
            full.clear();
            full.append(fname[..]);
            full.push(VTS_KEY_SEP);
            full.append(fkey[..]);
            vts_add_node(r, VTS_GRP_FG, full[..], status, in_b, out_b, req_ms, now_ms, cache_st, sc_slot, 0, false, 0, 0, false);
        }
    }
}

fn vts_log(r: Req&) {
    if !vts_enable || vts_shm < 0 || r.sr >= 0 { return; }
    let li = r.loc;
    if li < 0 || li >= vts_locs.len { return; }
    let L .= vts_locs[li];
    if L.enable != 1 || L.bypass_stats == 1 { return; }

    let status = hv_status(r);
    if vts_is_ignored_status(L.ignore_status, status) { return; }

    let c .= rc_of(r);
    var in_b = r.head_len;
    if c.h2s < 0 && c.h3s < 0 {
        if c.up >= 0 && up_pool.items[c.up].cb_total > 0 {
            in_b += up_pool.items[c.up].cb_total;
        } else if r.content_length_n > 0 && c.cl_left >= 0 && c.cl_left <= r.content_length_n {
            in_b += r.content_length_n - c.cl_left;
        }
    }
    let out_b = c.sent;
    let now_ms = ht_ms;
    var req_ms = now_ms - r.start_sec_ms;
    if req_ms < 0 { req_ms = 0; }
    let sc_slot = vts_status_code_slot(status);

    var cache_st: i64 = 0;
    var cache_pi: i64 = -1;
    if c.up >= 0 {
        let u .= up_pool.items[c.up];
        if u.cc.made && u.cc.status != 0 {
            cache_st = u.cc.status;
            cache_pi = u.cc.path;
        }
    }

    // 1. serverZones (zero-copy key slice)
    let sname = vts_server_name_slice(r);
    vts_add_node(r, VTS_GRP_NO, sname, status, in_b, out_b, req_ms, now_ms, cache_st, sc_slot, 0, false, 0, 0, false);

    // 2. upstreamZones (when stats_by_upstream on)
    if L.stats_by_upstream == 1 && c.up >= 0 {
        let u .= up_pool.items[c.up];
        if u.st.len > 0 && u.cur >= 0 {
            let st .= u.st[u.cur];
            if st.has_peer {
                var up_ms: i64 = 0;
                for k in u.st.len {
                    if u.st[k].status != 0 && u.st[k].response_time > 0 {
                        up_ms += u.st[k].response_time;
                    }
                }
                if up_ms < 0 { up_ms = 0; }
                let peer_s = rq_s(r, st.peer);
                if u.ub >= 0 && u.ub < up_blocks.len && up_blocks[u.ub].explicit && up_blocks[u.ub].port == 0 {
                    var ukey: u8[>..<] = [];
                    ukey.append(hs(up_blocks[u.ub].name));
                    ukey.push(VTS_KEY_SEP);
                    ukey.append(peer_s);
                    vts_add_node(r, VTS_GRP_UG, ukey[..], status, in_b, out_b, req_ms, now_ms, cache_st, sc_slot, up_ms, true, 0, 0, false);
                } else {
                    vts_add_node(r, VTS_GRP_UA, peer_s, status, in_b, out_b, req_ms, now_ms, cache_st, sc_slot, up_ms, true, 0, 0, false);
                }
            }
        }
    }

    // 3. filterZones (http-level and location-level)
    if L.filter == 1 && vts_filter_rules.len > 0 {
        vts_eval_filter_rules(r, -1, status, in_b, out_b, req_ms, now_ms, cache_st, sc_slot);
        if L.fk_loc >= 0 {
            vts_eval_filter_rules(r, L.fk_loc, status, in_b, out_b, req_ms, now_ms, cache_st, sc_slot);
        }
    }

    // 4. cacheZones
    if cache_st != 0 && cache_pi >= 0 && cache_pi < cc_paths.len {
        let P .= cc_paths[cache_pi];
        if P.zone >= 0 && P.zone < lz_zones.len {
            let cname = hs(lz_zones[P.zone].name);
            let cmax = if P.max_size == CC_MAX_OFF { 0 } else { P.max_size };
            let cused = if cz_shm(cache_pi) >= 0 { shm_load(cz_shm(cache_pi), 0) } else { 0 };
            vts_add_node(r, VTS_GRP_CC, cname, status, in_b, out_b, req_ms, now_ms, cache_st, sc_slot, 0, false, cmax, cused, true);
        }
    }
}
