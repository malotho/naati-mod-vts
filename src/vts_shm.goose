// Copyright 2026 The naati-mod-vts Authors
// SPDX-License-Identifier: Apache-2.0
// Lock-free shared-memory zone, time-window ring buffers, histograms, crash recovery, and dump persistence
// for naati-mod-vts. All updates use atomic CAS/fetch-add and seqlocks (zero locks held by Goose code).
import std;
import core.sys;
import core.errlog;
import http.hsys;
import http.htime;
import conf.http_conf;
import ext.vts.vts_conf;

let VTS_HDR_SIZE: i64 = 64;
let VTS_HDR_USED: i64 = 0;       // active live node count
let VTS_HDR_LOAD_MS: i64 = 8;    // zone creation epoch ms
let VTS_HDR_LAST_DUMP: i64 = 16; // last dump monotonic/wall ms
let VTS_HDR_RESTORED: i64 = 24;  // 0 -> 1 once dump file is loaded
let VTS_HDR_GEN: i64 = 32;       // bumped on delete/evict
let VTS_HDR_SEED: i64 = 40;      // shared random hash seed across all workers and reloads

// Slot states (low 8 bits; upper bits hold owner PID for INITING/DELETING)
let VTS_ST_EMPTY: i64 = 0;
let VTS_ST_LIVE: i64 = 1;
let VTS_ST_TOMB: i64 = 2;
let VTS_ST_INITING: i64 = 3;
let VTS_ST_DELETING: i64 = 4;

// Fixed offsets inside each SHM slot (all 8-byte aligned).
// Cache line 0 (0..63): immutable metadata while LIVE (read-only MESI-S across all cores).
let VSO_STATE: i64 = 0;
let VSO_EPOCH: i64 = 8;          // per-slot generation bumped on init, reset, delete, and repair
let VSO_HASH: i64 = 16;
let VSO_META: i64 = 24;          // (group & 0xff) | ((klen & 0xffff) << 8)
let VSO_HREQ_N: i64 = 32;
let VSO_HUP_N: i64 = 40;
// Cache line 1+ (64..): mutable counters (isolated from read-only lookup metadata).
let VSO_LAST_MS: i64 = 64;
let VSO_REQ: i64 = 72;
let VSO_IN: i64 = 80;
let VSO_OUT: i64 = 88;
let VSO_1XX: i64 = 96;
let VSO_2XX: i64 = 104;
let VSO_3XX: i64 = 112;
let VSO_4XX: i64 = 120;
let VSO_5XX: i64 = 128;
let VSO_REQ_MS: i64 = 136;
let VSO_UP_MS: i64 = 144;
let VSO_CMISS: i64 = 152;
let VSO_CBYP: i64 = 160;
let VSO_CEXP: i64 = 168;
let VSO_CSTALE: i64 = 176;
let VSO_CUPD: i64 = 184;
let VSO_CREV: i64 = 192;
let VSO_CHIT: i64 = 200;
let VSO_CSCARCE: i64 = 208;
let VSO_CMAX: i64 = 216;
let VSO_CUSED: i64 = 224;
let VSO_HREQ_CNT: i64 = 256;     // 32 * 8 = 256 (cache-line aligned)
let VSO_HUP_CNT: i64 = 512;      // 32 * 8 = 256
let VSO_HREQ_MS: i64 = 768;      // 32 * 8 = 256 (immutable while LIVE)
let VSO_HUP_MS: i64 = 1024;      // 32 * 8 = 256 (immutable while LIVE)
let VSO_KEY_SEQ: i64 = 1280;     // seqlock [8B ver][256B key] -> ends at 1544
let VTS_KEY_MAX: i64 = 256;
let VSO_RTQ_POS: i64 = 1544;     // monotonic ring write index for request times
let VSO_UTQ_POS: i64 = 1552;     // monotonic ring write index for upstream response times
let VSO_RTQ: i64 = 1560;         // 64 * 8 = 512 packed (dt_ms << 22) | dur_ms
let VSO_UTQ: i64 = 2072;         // 64 * 8 = 512 packed (dt_ms << 22) | dur_ms
let VSO_STATUS: i64 = 2584;      // optional (status_n + 1) * 8 bytes for measure_status_codes
let VTS_TQ_LEN: i64 = 64;

var vts_worker_idx: i64 = 0;
var vts_next_dump_mono: i64 = 0;
var vts_full_warn_sec: i64 = 0;

// Per-worker direct-mapped key -> slot cache (128 entries) validated by per-slot epoch
struct VtsWCache {
    epoch: i64 = -1,
    slot: i64 = -1,
    hash: i64 = 0,
    group: i64 = -1,
    klen: i64 = 0,
    key: u8[..256] = [],
    hreq_n: i64 = 0,
    hreq_ms: i64[32] = [0; 32],
}
var vts_wcache: VtsWCache[>..<] = [];

// Per-worker tick write-combining batch buffer (16 direct-mapped slots, validated per-slot by epoch,
// flushed when full, on every event-loop tick, and immediately before /status, limit_traffic, $vts_*, or exit).
struct VtsWbSlot {
    epoch: i64 = -1,
    slot: i64 = -1,
    req: i64 = 0,
    in_b: i64 = 0,
    out_b: i64 = 0,
    s1: i64 = 0, s2: i64 = 0, s3: i64 = 0, s4: i64 = 0, s5: i64 = 0,
    req_ms: i64 = 0,
    last_ms: i64 = 0,
    c_miss: i64 = 0, c_bypass: i64 = 0, c_exp: i64 = 0, c_stale: i64 = 0,
    c_upd: i64 = 0, c_rev: i64 = 0, c_hit: i64 = 0, c_scarce: i64 = 0,
    hn: i64 = 0,
    hcnt: i64[32] = [0; 32],
    tq_pos: i64 = 0,
    tq_w: i64[64] = [0; 64],
}
var vts_wb: VtsWbSlot[>..<] = [];
var vts_wb_dirty: bool = false;

// Snapshot of a node's counters read from SHM for display/variable/limit use
struct VtsSnap {
    slot: i64 = -1,
    group: i64 = 0,
    key: u8[..256] = [],
    last_ms: i64 = 0,
    req: i64 = 0,
    in_b: i64 = 0,
    out_b: i64 = 0,
    s1xx: i64 = 0,
    s2xx: i64 = 0,
    s3xx: i64 = 0,
    s4xx: i64 = 0,
    s5xx: i64 = 0,
    req_ms: i64 = 0,
    up_ms: i64 = 0,
    c_miss: i64 = 0,
    c_bypass: i64 = 0,
    c_expired: i64 = 0,
    c_stale: i64 = 0,
    c_updating: i64 = 0,
    c_revalidated: i64 = 0,
    c_hit: i64 = 0,
    c_scarce: i64 = 0,
    c_max: i64 = 0,
    c_used: i64 = 0,
    hreq_n: i64 = 0,
    hup_n: i64 = 0,
    hreq_ms: i64[32] = [0; 32],
    hreq_cnt: i64[32] = [0; 32],
    hup_ms: i64[32] = [0; 32],
    hup_cnt: i64[32] = [0; 32],
    rtq_pos: i64 = 0,
    utq_pos: i64 = 0,
    rtq: i64[64] = [0; 64],
    utq: i64[64] = [0; 64],
}

inline fn vts_slot_off(slot: i64) -> i64 {
    return VTS_HDR_SIZE + slot * vts_shm_stride;
}

inline fn vts_shm_store(z: i32, off: i64, val: i64) {
    var cur = shm_load(z, off);
    var tries = 0;
    while cur != val && tries < 1024 {
        if shm_cas(z, off, cur, val) != 0 { return; }
        cur = shm_load(z, off);
        tries++;
    }
}

fn vts_codes_equal(a: const i64[:], b: const i64[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len { if a[i] != b[i] { return false; } }
    return true;
}

fn vts_key_hash(group: i64, key: const u8[:]) -> i64 {
    // Deterministic across all workers and SIGHUP reloads, keyed by per-zone random vts_shm_seed.
    var h: u64 = vts_shm_seed ^ ((group as! u64) * 0x9e3779b97f4a7c15) ^ 0xcbf29ce484222325;
    for b in key {
        h ^= b;
        h *= 0x100000001b3;
    }
    h ^= h >> 30;
    h *= 0xbf58476d1ce4e5b9;
    h ^= h >> 27;
    h *= 0x94d049bb133111eb;
    h ^= h >> 31;
    let r = h as! i64;
    return if r == 0 { 1 } else { r };
}

fn vts_pack_tq(now_ms: i64, dur_ms: i64) -> i64 {
    var dt = now_ms - vts_shm_load_ms;
    if dt < 0 { dt = 0; }
    var d = dur_ms;
    if d < 0 { d = 0; }
    if d > 0x3fffff { d = 0x3fffff; }
    let dt1 = (dt + 1) & 0x1ffffffffff;
    return ((dt1 as! u64) << 22 | (d as! u64)) as! i64;
}

fn vts_unpack_tq_time(w: i64) -> i64 {
    if w == 0 { return 0; }
    let dt1 = ((w as! u64) >> 22) as! i64;
    if dt1 <= 0 { return 0; }
    return vts_shm_load_ms + dt1 - 1;
}

fn vts_unpack_tq_msec(w: i64) -> i64 {
    return ((w as! u64) & 0x3fffff) as! i64;
}

fn vts_tq_push(off_pos: i64, off_arr: i64, now_ms: i64, dur_ms: i64) {
    let idx = (shm_add(vts_shm, off_pos, 1) - 1) & (VTS_TQ_LEN - 1);
    let w = vts_pack_tq(now_ms, dur_ms);
    vts_shm_store(vts_shm, off_arr + idx * 8, w);
}

// Compute AMM or WMA average over the 64-slot ring buffer matching upstream v0.2.7.
fn vts_tq_average(tq: const i64[:], pos: i64, method: i64, period_ms: i64, now_ms: i64) -> i64 {
    if pos <= 0 { return 0; }
    let n = if pos < VTS_TQ_LEN - 1 { pos } else { VTS_TQ_LEN - 1 };
    let cutoff = if period_ms > 0 { now_ms - period_ms } else { 0 };
    var start = (pos - n) & (VTS_TQ_LEN - 1);
    var c: i64 = 0;
    var sum: i64 = 0;
    for i in n {
        let w = tq[(start + i) & (VTS_TQ_LEN - 1)];
        if w == 0 { continue; }
        let t = vts_unpack_tq_time(w);
        if cutoff < t {
            let m = vts_unpack_tq_msec(w);
            c++;
            if method == VTS_AVG_WMA { sum += m * c; } else { sum += m; }
        }
    }
    if c == 0 { return 0; }
    if method == VTS_AVG_WMA {
        return sum / (c * (c + 1) / 2);
    }
    return sum / c;
}

fn vts_master_init() -> bool {
    if !vts_enable {
        // Defer destroying any previous SHM until vts_bank_commit() so failed SIGHUP can roll back.
        vts_shm = -1;
        vts_shm_cur_name.clear();
        vts_shm_cur_size = 0;
        vts_shm_cur_sc_n = 0;
        vts_shm_cur_codes.clear();
        vts_shm_slots = 0;
        vts_shm_stride = 0;
        return true;
    }
    let zname = hs(vts_shm_name);
    let sc_n = if vts_measure_codes.len > 0 { vts_measure_codes.len + 1 } else { 0 };
    // Preserve existing SHM zone across SIGHUP if name, size, and exact status-code list match.
    if vts_shm >= 0 && vts_shm_cur_name[..] == zname && vts_shm_cur_size == vts_shm_size
        && vts_shm_cur_sc_n == sc_n && vts_codes_equal(vts_shm_cur_codes[..], vts_measure_codes[..]) {
        vts_shm_load_ms = shm_load(vts_shm, VTS_HDR_LOAD_MS);
        vts_shm_seed = shm_load(vts_shm, VTS_HDR_SEED) as! u64;
        return true;
    }
    // Stage new SHM in vts_shm_pend; never destroy vts_shm_old before vts_bank_commit().
    let raw_stride = VSO_STATUS + sc_n * 8;
    let stride = ((raw_stride + 63) / 64) * 64;
    var usable = vts_shm_size - VTS_HDR_SIZE;
    if usable < stride * 4 { usable = stride * 4; }
    let nslots = usable / stride;
    let total_bytes = VTS_HDR_SIZE + nslots * stride;
    let fd = shm_create(total_bytes);
    if fd < 0 {
        hc_err.clear();
        format(hc_err, "vhost_traffic_status: shm_create(", total_bytes, ") failed");
        return false;
    }
    vts_shm_pend = fd;
    vts_shm = fd;
    vts_shm_cur_name.clear();
    if zname.len <= 128 { vts_shm_cur_name.append(zname); } else { vts_shm_cur_name.append(zname[..128]); }
    vts_shm_cur_size = vts_shm_size;
    vts_shm_cur_sc_n = sc_n;
    vts_shm_cur_codes.clear();
    for x in vts_measure_codes { vts_shm_cur_codes.push(x); }
    vts_shm_slots = nslots;
    vts_shm_stride = stride;
    vts_shm_load_ms = hio_real_ms();
    var rb: u8[8] = [0; 8];
    let _ = tls_rand(rb[..]);
    vts_shm_seed = (rb[0] as u64) | ((rb[1] as u64) << 8) | ((rb[2] as u64) << 16) | ((rb[3] as u64) << 24)
        | ((rb[4] as u64) << 32) | ((rb[5] as u64) << 40) | ((rb[6] as u64) << 48) | ((rb[7] as u64) << 56);
    if vts_shm_seed == 0 { vts_shm_seed = 0x517cc1b727220a95; }
    vts_shm_store(vts_shm, VTS_HDR_LOAD_MS, vts_shm_load_ms);
    vts_shm_store(vts_shm, VTS_HDR_GEN, 1);
    vts_shm_store(vts_shm, VTS_HDR_SEED, vts_shm_seed as! i64);
    // Load persisted dump snapshot in master BEFORE fork() so all workers see restored data immediately.
    vts_dump_restore();
    return true;
}

fn vts_clear_slot_counters(off: i64) {
    vts_shm_store(vts_shm, off + VSO_REQ, 0);
    vts_shm_store(vts_shm, off + VSO_IN, 0);
    vts_shm_store(vts_shm, off + VSO_OUT, 0);
    vts_shm_store(vts_shm, off + VSO_1XX, 0);
    vts_shm_store(vts_shm, off + VSO_2XX, 0);
    vts_shm_store(vts_shm, off + VSO_3XX, 0);
    vts_shm_store(vts_shm, off + VSO_4XX, 0);
    vts_shm_store(vts_shm, off + VSO_5XX, 0);
    vts_shm_store(vts_shm, off + VSO_REQ_MS, 0);
    vts_shm_store(vts_shm, off + VSO_UP_MS, 0);
    vts_shm_store(vts_shm, off + VSO_CMISS, 0);
    vts_shm_store(vts_shm, off + VSO_CBYP, 0);
    vts_shm_store(vts_shm, off + VSO_CEXP, 0);
    vts_shm_store(vts_shm, off + VSO_CSTALE, 0);
    vts_shm_store(vts_shm, off + VSO_CUPD, 0);
    vts_shm_store(vts_shm, off + VSO_CREV, 0);
    vts_shm_store(vts_shm, off + VSO_CHIT, 0);
    vts_shm_store(vts_shm, off + VSO_CSCARCE, 0);
    vts_shm_store(vts_shm, off + VSO_CMAX, 0);
    vts_shm_store(vts_shm, off + VSO_CUSED, 0);
    for i in VTS_BUCKET_MAX {
        vts_shm_store(vts_shm, off + VSO_HREQ_CNT + i * 8, 0);
        vts_shm_store(vts_shm, off + VSO_HUP_CNT + i * 8, 0);
    }
    vts_shm_store(vts_shm, off + VSO_RTQ_POS, 0);
    vts_shm_store(vts_shm, off + VSO_UTQ_POS, 0);
    for i in VTS_TQ_LEN {
        vts_shm_store(vts_shm, off + VSO_RTQ + i * 8, 0);
        vts_shm_store(vts_shm, off + VSO_UTQ + i * 8, 0);
    }
    for i in vts_shm_cur_sc_n {
        vts_shm_store(vts_shm, off + VSO_STATUS + i * 8, 0);
    }
}

fn vts_repair_slot_if_dead(slot: i64, dead_pid: i32) {
    let off = vts_slot_off(slot);
    let st = shm_load(vts_shm, off + VSO_STATE);
    let kind = st & 0xff;
    if kind != VTS_ST_INITING && kind != VTS_ST_DELETING { return; }
    let owner = (st >> 8) as i32;
    let is_dead = (dead_pid > 0 && owner == dead_pid) || (owner > 0 && proc_kill(owner, 0) == -3);
    if !is_dead { return; }
    // Claim exclusive ownership BEFORE touching VSO_KEY_SEQ, preserving INITING/DELETING kind so
    // VTS_HDR_USED remains exact even if this repairer itself crashes before transitioning to TOMB.
    let rep_st = kind | (proc_getpid() << 8);
    if shm_cas(vts_shm, off + VSO_STATE, st, rep_st) == 0 { return; }
    shm_add(vts_shm, off + VSO_EPOCH, 1);
    let kver = shm_load(vts_shm, off + VSO_KEY_SEQ);
    if (kver & 1) != 0 {
        var zeros: u8[256] = [0; 256];
        let _ = shm_repair(vts_shm, off + VSO_KEY_SEQ, kver, zeros[..]);
    }
    vts_shm_store(vts_shm, off + VSO_HASH, 0);
    vts_shm_store(vts_shm, off + VSO_META, 0);
    let _ = shm_cas(vts_shm, off + VSO_STATE, rep_st, VTS_ST_TOMB);
    if kind == VTS_ST_DELETING {
        let u = shm_add(vts_shm, VTS_HDR_USED, -1);
        if u < 0 { vts_shm_store(vts_shm, VTS_HDR_USED, 0); }
    }
    shm_add(vts_shm, VTS_HDR_GEN, 1);
}

fn vts_master_worker_crashed(pid: i32) {
    if !vts_enable || vts_shm < 0 { return; }
    for s in vts_shm_slots {
        vts_repair_slot_if_dead(s, pid);
    }
}

fn vts_read_key(off: i64, klen: i64, out: u8[..256]&) -> bool {
    if klen < 0 || klen > VTS_KEY_MAX { return false; }
    var buf: u8[256] = [0; 256];
    let ver = shm_read(vts_shm, off + VSO_KEY_SEQ, buf[..]);
    if ver < 0 { return false; }
    out.clear();
    out.append(buf[..klen]);
    return true;
}

fn vts_write_key(off: i64, key: const u8[:]) -> bool {
    var buf: u8[256] = [0; 256];
    let n = if key.len > VTS_KEY_MAX { VTS_KEY_MAX } else { key.len };
    for i in n { buf[i] = key[i]; }
    for _ in 16 {
        let ver = shm_load(vts_shm, off + VSO_KEY_SEQ);
        if (ver & 1) != 0 {
            if shm_repair(vts_shm, off + VSO_KEY_SEQ, ver, buf[..]) != 0 { return true; }
            continue;
        }
        if shm_write_if(vts_shm, off + VSO_KEY_SEQ, ver, buf[..]) >= 0 { return true; }
    }
    return false;
}

// Wait briefly for a live INITING/DELETING slot to settle; repairs if owner is dead.
fn vts_wait_transient_slot(slot: i64) -> i64 {
    let off = vts_slot_off(slot);
    for spin in 2048 {
        let st = shm_load(vts_shm, off + VSO_STATE);
        let kind = st & 0xff;
        if kind != VTS_ST_INITING && kind != VTS_ST_DELETING { return st; }
        if (spin & 63) == 63 { vts_repair_slot_if_dead(slot, 0); }
    }
    vts_repair_slot_if_dead(slot, 0);
    return shm_load(vts_shm, off + VSO_STATE);
}

// Filter group prefix match for vhost_traffic_status_filter_max_node (matching upstream strncmp behavior).
fn vts_filter_key_matches_cap(key: const u8[:]) -> bool {
    if vts_filter_max_node <= 0 { return false; }
    // Key for FG is "<filter_group>\x1f<filter_name>"
    var sep = -1;
    for ch, i in key { if ch == VTS_KEY_SEP { sep = i; break; } }
    let grp = if sep >= 0 { key[..sep] } else { key };
    if vts_filter_max_matches.len == 0 { return true; }
    for m in vts_filter_max_matches {
        let ms = hs(m);
        if grp.len >= ms.len && grp[..ms.len] == ms { return true; }
    }
    return false;
}

// Enforce vhost_traffic_status_filter_max_node by evicting LRU matching FG slots until below cap.
fn vts_maybe_evict_filter_lru(new_key: const u8[:]) {
    if !vts_filter_key_matches_cap(new_key) { return; }
    var kbuf: u8[..256] = [];
    for _ in 8 {
        var count: i64 = 0;
        var lru_slot: i64 = -1;
        var lru_ms: i64 = 9223372036854775807;
        for s in vts_shm_slots {
            let off = vts_slot_off(s);
            if shm_load(vts_shm, off + VSO_STATE) != VTS_ST_LIVE { continue; }
            let meta = shm_load(vts_shm, off + VSO_META);
            if (meta & 0xff) != VTS_GRP_FG { continue; }
            let klen = (meta >> 8) & 0xffff;
            if !vts_read_key(off, klen, kbuf) { continue; }
            if !vts_filter_key_matches_cap(kbuf[..]) { continue; }
            count++;
            let lm = shm_load(vts_shm, off + VSO_LAST_MS);
            if lm < lru_ms {
                lru_ms = lm;
                lru_slot = s;
            }
        }
        if count < vts_filter_max_node || lru_slot < 0 { return; }
        let _ = vts_delete_slot(lru_slot);
    }
}

fn vts_delete_slot(slot: i64) -> bool {
    let off = vts_slot_off(slot);
    let pid = proc_getpid();
    let del_st = VTS_ST_DELETING | (pid << 8);
    if shm_cas(vts_shm, off + VSO_STATE, VTS_ST_LIVE, del_st) == 0 { return false; }
    shm_add(vts_shm, off + VSO_EPOCH, 1);
    vts_clear_slot_counters(off);
    vts_shm_store(vts_shm, off + VSO_HASH, 0);
    vts_shm_store(vts_shm, off + VSO_META, 0);
    let _ = shm_cas(vts_shm, off + VSO_STATE, del_st, VTS_ST_TOMB);
    let u = shm_add(vts_shm, VTS_HDR_USED, -1);
    if u < 0 { vts_shm_store(vts_shm, VTS_HDR_USED, 0); }
    shm_add(vts_shm, VTS_HDR_GEN, 1);
    return true;
}

fn vts_reset_slot(slot: i64) -> bool {
    let off = vts_slot_off(slot);
    if shm_load(vts_shm, off + VSO_STATE) != VTS_ST_LIVE { return false; }
    // Bump per-slot epoch BEFORE clearing counters so any pending pre-reset vts_wb batch on other
    // workers discards itself instead of adding pre-reset counts back after reset.
    shm_add(vts_shm, off + VSO_EPOCH, 1);
    vts_clear_slot_counters(off);
    return true;
}

fn vts_delete_slot_if_group(slot: i64, grp: i64) -> bool {
    let off = vts_slot_off(slot);
    let ep = shm_load(vts_shm, off + VSO_EPOCH);
    if shm_load(vts_shm, off + VSO_STATE) != VTS_ST_LIVE { return false; }
    if (shm_load(vts_shm, off + VSO_META) & 0xff) != grp { return false; }
    let pid = proc_getpid();
    let del_st = VTS_ST_DELETING | (pid << 8);
    if shm_cas(vts_shm, off + VSO_STATE, VTS_ST_LIVE, del_st) == 0 { return false; }
    if shm_load(vts_shm, off + VSO_EPOCH) != ep || (shm_load(vts_shm, off + VSO_META) & 0xff) != grp {
        // Slot was recycled into another group before our CAS; restore LIVE without modifying it.
        let _ = shm_cas(vts_shm, off + VSO_STATE, del_st, VTS_ST_LIVE);
        return false;
    }
    shm_add(vts_shm, off + VSO_EPOCH, 1);
    vts_clear_slot_counters(off);
    vts_shm_store(vts_shm, off + VSO_HASH, 0);
    vts_shm_store(vts_shm, off + VSO_META, 0);
    let _ = shm_cas(vts_shm, off + VSO_STATE, del_st, VTS_ST_TOMB);
    let u = shm_add(vts_shm, VTS_HDR_USED, -1);
    if u < 0 { vts_shm_store(vts_shm, VTS_HDR_USED, 0); }
    shm_add(vts_shm, VTS_HDR_GEN, 1);
    return true;
}

fn vts_reset_slot_if_group(slot: i64, grp: i64) -> bool {
    let off = vts_slot_off(slot);
    let ep = shm_load(vts_shm, off + VSO_EPOCH);
    if shm_load(vts_shm, off + VSO_STATE) != VTS_ST_LIVE { return false; }
    if (shm_load(vts_shm, off + VSO_META) & 0xff) != grp { return false; }
    if shm_load(vts_shm, off + VSO_STATE) != VTS_ST_LIVE || shm_load(vts_shm, off + VSO_EPOCH) != ep { return false; }
    shm_add(vts_shm, off + VSO_EPOCH, 1);
    vts_clear_slot_counters(off);
    return true;
}

fn vts_wcache_ensure() {
    if vts_wcache.len == 0 {
        for _ in 128 { vts_wcache.push(VtsWCache {}); }
    }
    if vts_wb.len == 0 {
        for _ in 16 { vts_wb.push(VtsWbSlot {}); }
    }
}

fn vts_wcache_fill_hist(cw: VtsWCache&, slot: i64) {
    let off = vts_slot_off(slot);
    var hn = shm_load(vts_shm, off + VSO_HREQ_N);
    if hn < 0 { hn = 0; }
    if hn > VTS_BUCKET_MAX { hn = VTS_BUCKET_MAX; }
    cw.hreq_n = hn;
    for bi in hn { cw.hreq_ms[bi] = shm_load(vts_shm, off + VSO_HREQ_MS + bi * 8); }
}

fn vts_wb_clear(wi: i64) {
    var e .= vts_wb[wi];
    e.req = 0;
    e.in_b = 0; e.out_b = 0;
    e.s1 = 0; e.s2 = 0; e.s3 = 0; e.s4 = 0; e.s5 = 0;
    e.req_ms = 0; e.last_ms = 0;
    e.c_miss = 0; e.c_bypass = 0; e.c_exp = 0; e.c_stale = 0;
    e.c_upd = 0; e.c_rev = 0; e.c_hit = 0; e.c_scarce = 0;
    for bi in e.hn { e.hcnt[bi] = 0; }
    e.hn = 0;
    e.tq_pos = 0;
}

fn vts_wb_flush_one(wi: i64) {
    var e .= vts_wb[wi];
    if e.req == 0 { return; }
    let slot = e.slot;
    let epoch = e.epoch;
    let req = e.req;
    if vts_shm < 0 || slot < 0 || slot >= vts_shm_slots {
        vts_wb_clear(wi);
        return;
    }
    let off = vts_slot_off(slot);
    // Validate per-slot state and epoch (never dropped by unrelated deletions/evictions).
    var st = shm_load(vts_shm, off + VSO_STATE);
    if (st & 0xff) == VTS_ST_DELETING { st = vts_wait_transient_slot(slot); }
    if st != VTS_ST_LIVE || shm_load(vts_shm, off + VSO_EPOCH) != epoch {
        vts_wb_clear(wi);
        return;
    }
    if e.last_ms > shm_load(vts_shm, off + VSO_LAST_MS) {
        vts_shm_store(vts_shm, off + VSO_LAST_MS, e.last_ms);
    }
    shm_add(vts_shm, off + VSO_REQ, req);
    if e.in_b > 0 { shm_add(vts_shm, off + VSO_IN, e.in_b); }
    if e.out_b > 0 { shm_add(vts_shm, off + VSO_OUT, e.out_b); }
    if e.s1 > 0 { shm_add(vts_shm, off + VSO_1XX, e.s1); }
    if e.s2 > 0 { shm_add(vts_shm, off + VSO_2XX, e.s2); }
    if e.s3 > 0 { shm_add(vts_shm, off + VSO_3XX, e.s3); }
    if e.s4 > 0 { shm_add(vts_shm, off + VSO_4XX, e.s4); }
    if e.s5 > 0 { shm_add(vts_shm, off + VSO_5XX, e.s5); }
    if e.req_ms > 0 { shm_add(vts_shm, off + VSO_REQ_MS, e.req_ms); }
    if e.c_miss > 0 { shm_add(vts_shm, off + VSO_CMISS, e.c_miss); }
    if e.c_bypass > 0 { shm_add(vts_shm, off + VSO_CBYP, e.c_bypass); }
    if e.c_exp > 0 { shm_add(vts_shm, off + VSO_CEXP, e.c_exp); }
    if e.c_stale > 0 { shm_add(vts_shm, off + VSO_CSTALE, e.c_stale); }
    if e.c_upd > 0 { shm_add(vts_shm, off + VSO_CUPD, e.c_upd); }
    if e.c_rev > 0 { shm_add(vts_shm, off + VSO_CREV, e.c_rev); }
    if e.c_hit > 0 { shm_add(vts_shm, off + VSO_CHIT, e.c_hit); }
    if e.c_scarce > 0 { shm_add(vts_shm, off + VSO_CSCARCE, e.c_scarce); }
    for bi in e.hn {
        if e.hcnt[bi] > 0 {
            shm_add(vts_shm, off + VSO_HREQ_CNT + bi * 8, e.hcnt[bi]);
        }
    }
    if e.tq_pos > 0 {
        let n = if e.tq_pos < VTS_TQ_LEN { e.tq_pos } else { VTS_TQ_LEN };
        let start = (e.tq_pos - n) & (VTS_TQ_LEN - 1);
        let base = shm_add(vts_shm, off + VSO_RTQ_POS, n) - n;
        for ti in n {
            let idx = (base + ti) & (VTS_TQ_LEN - 1);
            let w = e.tq_w[(start + ti) & (VTS_TQ_LEN - 1)];
            vts_shm_store(vts_shm, off + VSO_RTQ + idx * 8, w);
        }
    }
    vts_wb_clear(wi);
}

fn vts_wb_flush_all() {
    if !vts_wb_dirty { return; }
    vts_wb_dirty = false;
    for wi in vts_wb.len {
        if vts_wb[wi].req > 0 { vts_wb_flush_one(wi); }
    }
}

// Fast lookup returning slot index, per-worker cache index, and per-slot epoch (-1 if miss).
fn vts_find_slot_ex(group: i64, key0: const u8[:], out_ci: i64&, out_epoch: i64&) -> i64 {
    out_ci = -1;
    out_epoch = -1;
    if vts_shm < 0 || vts_shm_slots <= 0 { return -1; }
    let key = if key0.len > VTS_KEY_MAX { key0[..VTS_KEY_MAX] } else { key0 };
    let h = vts_key_hash(group, key);

    vts_wcache_ensure();
    let ci = ((h as! u64) & 127) as i64;
    let ce .= vts_wcache[ci];
    if ce.slot >= 0 && ce.hash == h && ce.group == group && ce.klen == key.len && ce.key[..] == key {
        let off = vts_slot_off(ce.slot);
        if shm_load(vts_shm, off + VSO_STATE) == VTS_ST_LIVE && shm_load(vts_shm, off + VSO_EPOCH) == ce.epoch {
            out_ci = ci;
            out_epoch = ce.epoch;
            return ce.slot;
        }
    }

    let start = ((h as! u64) % (vts_shm_slots as! u64)) as i64;
    var kbuf: u8[..256] = [];
    for step in vts_shm_slots {
        let s = (start + step) % vts_shm_slots;
        let off = vts_slot_off(s);
        var st = shm_load(vts_shm, off + VSO_STATE);
        if st == VTS_ST_EMPTY { return -1; }
        if (st & 0xff) == VTS_ST_INITING || (st & 0xff) == VTS_ST_DELETING {
            st = vts_wait_transient_slot(s);
        }
        if st != VTS_ST_LIVE { continue; }
        let ep = shm_load(vts_shm, off + VSO_EPOCH);
        if shm_load(vts_shm, off + VSO_STATE) != VTS_ST_LIVE { continue; }
        if shm_load(vts_shm, off + VSO_HASH) != h { continue; }
        let meta = shm_load(vts_shm, off + VSO_META);
        if (meta & 0xff) != group || ((meta >> 8) & 0xffff) != key.len { continue; }
        if !vts_read_key(off, key.len, kbuf) { continue; }
        if shm_load(vts_shm, off + VSO_STATE) == VTS_ST_LIVE && shm_load(vts_shm, off + VSO_EPOCH) == ep && kbuf[..] == key {
            var cw .= vts_wcache[ci];
            cw.epoch = ep;
            cw.slot = s;
            cw.hash = h;
            cw.group = group;
            cw.klen = key.len;
            cw.key.clear();
            cw.key.append(key);
            vts_wcache_fill_hist(cw, s);
            out_ci = ci;
            out_epoch = ep;
            return s;
        }
    }
    return -1;
}

// Find existing live slot for (group, key); returns -1 if not found.
fn vts_find_slot(group: i64, key0: const u8[:]) -> i64 {
    var ci: i64 = -1;
    var ep: i64 = -1;
    return vts_find_slot_ex(group, key0, ci, ep);
}

fn vts_slot_matches_live(off: i64, h: i64, group: i64, key: const u8[:], kbuf: u8[..256]&) -> bool {
    let ep = shm_load(vts_shm, off + VSO_EPOCH);
    if shm_load(vts_shm, off + VSO_STATE) != VTS_ST_LIVE { return false; }
    if shm_load(vts_shm, off + VSO_HASH) != h { return false; }
    let meta = shm_load(vts_shm, off + VSO_META);
    if (meta & 0xff) != group || ((meta >> 8) & 0xffff) != key.len { return false; }
    if !vts_read_key(off, key.len, kbuf) { return false; }
    return shm_load(vts_shm, off + VSO_STATE) == VTS_ST_LIVE && shm_load(vts_shm, off + VSO_EPOCH) == ep && kbuf[..] == key;
}

fn vts_abort_init_slot(toff: i64, init_st: i64) {
    shm_add(vts_shm, toff + VSO_EPOCH, 1);
    vts_shm_store(vts_shm, toff + VSO_HASH, 0);
    vts_shm_store(vts_shm, toff + VSO_META, 0);
    let _ = shm_cas(vts_shm, toff + VSO_STATE, init_st, VTS_ST_TOMB);
}

// Populate a claimed INITING slot and publish LIVE using a deadlock-free, sequentially consistent
// 3-step duplicate check: (1) pre-publish scan [0..dist) waiting on INITING (aborting with -2 if
// spin-wait times out), (2) pre-publish scan (dist..EMPTY) for already-LIVE duplicates, and
// (3) post-publish scan [0..dist) deleting self if an earlier slot published concurrently.
fn vts_finish_init_slot(target: i64, start: i64, init_st: i64, h: i64, group: i64, key: const u8[:], li: i64, created: bool&) -> i64 {
    let toff = vts_slot_off(target);
    let ep = shm_add(vts_shm, toff + VSO_EPOCH, 1);
    vts_clear_slot_counters(toff);
    vts_shm_store(vts_shm, toff + VSO_HASH, h);
    vts_shm_store(vts_shm, toff + VSO_META, (group & 0xff) | ((key.len & 0xffff) << 8));
    vts_shm_store(vts_shm, toff + VSO_LAST_MS, hio_real_ms());
    var hn: i64 = 0;
    if li >= 0 && li < vts_locs.len && vts_locs[li].hist_start >= 0 && vts_locs[li].hist_n > 0 {
        let hs0 = vts_locs[li].hist_start;
        hn = vts_locs[li].hist_n;
        if hn > VTS_BUCKET_MAX { hn = VTS_BUCKET_MAX; }
        for bi in hn {
            let ms = vts_hist_vals[hs0 + bi];
            vts_shm_store(vts_shm, toff + VSO_HREQ_MS + bi * 8, ms);
            vts_shm_store(vts_shm, toff + VSO_HUP_MS + bi * 8, ms);
        }
    }
    vts_shm_store(vts_shm, toff + VSO_HREQ_N, hn);
    vts_shm_store(vts_shm, toff + VSO_HUP_N, hn);
    if !vts_write_key(toff, key) {
        vts_abort_init_slot(toff, init_st);
        return -1;
    }

    let dist = (target - start + vts_shm_slots) % vts_shm_slots;
    var kbuf: u8[..256] = [];

    // Step 1: pre-publish scan [0..dist) waiting on any earlier transient slot (acyclic -> deadlock-free).
    for step in dist {
        let s = (start + step) % vts_shm_slots;
        let off = vts_slot_off(s);
        var st = shm_load(vts_shm, off + VSO_STATE);
        if (st & 0xff) == VTS_ST_INITING || (st & 0xff) == VTS_ST_DELETING {
            st = vts_wait_transient_slot(s);
            if (st & 0xff) == VTS_ST_INITING || (st & 0xff) == VTS_ST_DELETING {
                vts_abort_init_slot(toff, init_st);
                return -2;
            }
        }
        if st == VTS_ST_LIVE && vts_slot_matches_live(off, h, group, key, kbuf) {
            vts_abort_init_slot(toff, init_st);
            created = false;
            return s;
        }
    }

    // Step 2: pre-publish non-waiting scan (dist..first EMPTY) for any already-LIVE duplicate.
    for step in dist + 1..vts_shm_slots {
        let s = (start + step) % vts_shm_slots;
        let off = vts_slot_off(s);
        let st = shm_load(vts_shm, off + VSO_STATE);
        if st == VTS_ST_EMPTY { break; }
        if st == VTS_ST_LIVE && vts_slot_matches_live(off, h, group, key, kbuf) {
            vts_abort_init_slot(toff, init_st);
            created = false;
            return s;
        }
    }

    let _ = shm_cas(vts_shm, toff + VSO_STATE, init_st, VTS_ST_LIVE);
    shm_add(vts_shm, VTS_HDR_USED, 1);

    // Step 3: post-publish scan [0..dist) so any worker that claimed an earlier tombstone concurrently
    // always wins and the higher-distance slot cleanly deletes itself (zero duplicates, zero double-deletes).
    if dist > 0 {
        for step in dist {
            let s = (start + step) % vts_shm_slots;
            let off = vts_slot_off(s);
            var st = shm_load(vts_shm, off + VSO_STATE);
            if (st & 0xff) == VTS_ST_INITING || (st & 0xff) == VTS_ST_DELETING {
                st = vts_wait_transient_slot(s);
                if (st & 0xff) == VTS_ST_INITING || (st & 0xff) == VTS_ST_DELETING {
                    let _ = vts_delete_slot(target);
                    created = false;
                    return -2;
                }
            }
            if st == VTS_ST_LIVE && vts_slot_matches_live(off, h, group, key, kbuf) {
                let _ = vts_delete_slot(target);
                created = false;
                return s;
            }
        }
    }

    created = true;
    vts_wcache_ensure();
    let ci = ((h as! u64) & 127) as i64;
    var cw .= vts_wcache[ci];
    cw.epoch = ep;
    cw.slot = target;
    cw.hash = h;
    cw.group = group;
    cw.klen = key.len;
    cw.key.clear();
    cw.key.append(key);
    vts_wcache_fill_hist(cw, target);
    return target;
}

// Find or create a slot for (group, key); initializes histogram thresholds from location li if created.
fn vts_get_or_create_slot(group: i64, key0: const u8[:], li: i64, created: bool&) -> i64 {
    created = false;
    if vts_shm < 0 || vts_shm_slots <= 0 { return -1; }
    let key = if key0.len > VTS_KEY_MAX { key0[..VTS_KEY_MAX] } else { key0 };
    let existing = vts_find_slot(group, key);
    if existing >= 0 { return existing; }

    if group == VTS_GRP_FG && vts_filter_max_node > 0 {
        vts_maybe_evict_filter_lru(key);
    }

    let h = vts_key_hash(group, key);
    let start = ((h as! u64) % (vts_shm_slots as! u64)) as i64;
    let pid = proc_getpid();
    let init_st = VTS_ST_INITING | (pid << 8);
    var kbuf: u8[..256] = [];

    for _ in 6 {
        var first_tomb: i64 = -1;
        var saw_transient = false;
        var retry = false;
        for step in vts_shm_slots {
            let s = (start + step) % vts_shm_slots;
            let off = vts_slot_off(s);
            var st = shm_load(vts_shm, off + VSO_STATE);
            if (st & 0xff) == VTS_ST_INITING || (st & 0xff) == VTS_ST_DELETING {
                st = vts_wait_transient_slot(s);
                if (st & 0xff) == VTS_ST_INITING || (st & 0xff) == VTS_ST_DELETING {
                    saw_transient = true;
                    continue;
                }
            }
            if st == VTS_ST_LIVE {
                if vts_slot_matches_live(off, h, group, key, kbuf) { return s; }
                continue;
            }
            if st == VTS_ST_TOMB {
                if first_tomb < 0 { first_tomb = s; }
                continue;
            }
            if st == VTS_ST_EMPTY {
                if saw_transient { retry = true; break; }
                let target = if first_tomb >= 0 { first_tomb } else { s };
                let expect = if first_tomb >= 0 { VTS_ST_TOMB } else { VTS_ST_EMPTY };
                let toff = vts_slot_off(target);
                if shm_cas(vts_shm, toff + VSO_STATE, expect, init_st) != 0 {
                    let res = vts_finish_init_slot(target, start, init_st, h, group, key, li, created);
                    if res == -2 { retry = true; break; }
                    return res;
                }
                retry = true;
                break;
            }
        }
        if retry { continue; }
        if !saw_transient && first_tomb >= 0 {
            let toff = vts_slot_off(first_tomb);
            if shm_cas(vts_shm, toff + VSO_STATE, VTS_ST_TOMB, init_st) != 0 {
                let res = vts_finish_init_slot(first_tomb, start, init_st, h, group, key, li, created);
                if res == -2 { continue; }
                return res;
            }
        }
    }
    if ht_sec - vts_full_warn_sec >= 60 {
        vts_full_warn_sec = ht_sec;
        elog(L_WARN, "vhost_traffic_status: shared memory zone is full");
    }
    return -1;
}

// Read a consistent snapshot of a live slot; returns false if slot is not LIVE or changed mid-read.
fn vts_read_snap(slot: i64, out: VtsSnap&) -> bool {
    if vts_shm < 0 || slot < 0 || slot >= vts_shm_slots { return false; }
    let off = vts_slot_off(slot);
    for _ in 4 {
        let ep1 = shm_load(vts_shm, off + VSO_EPOCH);
        if shm_load(vts_shm, off + VSO_STATE) != VTS_ST_LIVE { return false; }
        let meta = shm_load(vts_shm, off + VSO_META);
        let grp = meta & 0xff;
        let klen = (meta >> 8) & 0xffff;
        if !vts_read_key(off, klen, out.key) { continue; }
        out.slot = slot;
        out.group = grp;
        out.last_ms = shm_load(vts_shm, off + VSO_LAST_MS);
        out.req = shm_load(vts_shm, off + VSO_REQ);
        out.in_b = shm_load(vts_shm, off + VSO_IN);
        out.out_b = shm_load(vts_shm, off + VSO_OUT);
        out.s1xx = shm_load(vts_shm, off + VSO_1XX);
        out.s2xx = shm_load(vts_shm, off + VSO_2XX);
        out.s3xx = shm_load(vts_shm, off + VSO_3XX);
        out.s4xx = shm_load(vts_shm, off + VSO_4XX);
        out.s5xx = shm_load(vts_shm, off + VSO_5XX);
        out.req_ms = shm_load(vts_shm, off + VSO_REQ_MS);
        out.up_ms = shm_load(vts_shm, off + VSO_UP_MS);
        out.c_miss = shm_load(vts_shm, off + VSO_CMISS);
        out.c_bypass = shm_load(vts_shm, off + VSO_CBYP);
        out.c_expired = shm_load(vts_shm, off + VSO_CEXP);
        out.c_stale = shm_load(vts_shm, off + VSO_CSTALE);
        out.c_updating = shm_load(vts_shm, off + VSO_CUPD);
        out.c_revalidated = shm_load(vts_shm, off + VSO_CREV);
        out.c_hit = shm_load(vts_shm, off + VSO_CHIT);
        out.c_scarce = shm_load(vts_shm, off + VSO_CSCARCE);
        out.c_max = shm_load(vts_shm, off + VSO_CMAX);
        out.c_used = shm_load(vts_shm, off + VSO_CUSED);
        var hrn = shm_load(vts_shm, off + VSO_HREQ_N);
        if hrn < 0 { hrn = 0; }
        if hrn > VTS_BUCKET_MAX { hrn = VTS_BUCKET_MAX; }
        out.hreq_n = hrn;
        var hun = shm_load(vts_shm, off + VSO_HUP_N);
        if hun < 0 { hun = 0; }
        if hun > VTS_BUCKET_MAX { hun = VTS_BUCKET_MAX; }
        out.hup_n = hun;
        for i in hrn {
            out.hreq_ms[i] = shm_load(vts_shm, off + VSO_HREQ_MS + i * 8);
            out.hreq_cnt[i] = shm_load(vts_shm, off + VSO_HREQ_CNT + i * 8);
        }
        for i in hun {
            out.hup_ms[i] = shm_load(vts_shm, off + VSO_HUP_MS + i * 8);
            out.hup_cnt[i] = shm_load(vts_shm, off + VSO_HUP_CNT + i * 8);
        }
        out.rtq_pos = shm_load(vts_shm, off + VSO_RTQ_POS);
        out.utq_pos = shm_load(vts_shm, off + VSO_UTQ_POS);
        for i in VTS_TQ_LEN {
            out.rtq[i] = shm_load(vts_shm, off + VSO_RTQ + i * 8);
            out.utq[i] = shm_load(vts_shm, off + VSO_UTQ + i * 8);
        }
        if shm_load(vts_shm, off + VSO_STATE) == VTS_ST_LIVE && shm_load(vts_shm, off + VSO_EPOCH) == ep1 {
            return true;
        }
    }
    return false;
}

// ---- Dump persistence (version 2 + CRC32 + atomic rename) ----

fn vts_crc32(data: const u8[:]) -> u32 {
    var crc: u32 = 0xffffffff;
    for b in data {
        crc ^= b;
        for _ in 8 {
            if (crc & 1) != 0 { crc = (crc >> 1) ^ 0xedb88320; }
            else { crc = crc >> 1; }
        }
    }
    return crc ^ 0xffffffff;
}

fn vts_put_u32(out: u8[>..]&, v: u32) {
    out.push((v & 0xff) as u8);
    out.push(((v >> 8) & 0xff) as u8);
    out.push(((v >> 16) & 0xff) as u8);
    out.push(((v >> 24) & 0xff) as u8);
}

fn vts_put_i64(out: u8[>..]&, v: i64) {
    let u = v as! u64;
    for i in 8 { out.push(((u >> ((i * 8) as u64)) & 0xff) as u8); }
}

fn vts_get_u32(b: const u8[:], at: i64) -> u32 {
    return (b[at] as u32) | ((b[at + 1] as u32) << 8) | ((b[at + 2] as u32) << 16) | ((b[at + 3] as u32) << 24);
}

fn vts_get_i64(b: const u8[:], at: i64) -> i64 {
    var u: u64 = 0;
    for i in 8 { u |= (b[at + i] as u64) << ((i * 8) as u64); }
    return u as! i64;
}

fn vts_dump_execute() {
    if !vts_enable || !vts_dump || vts_shm < 0 || vts_dump_file.len == 0 { return; }
    var payload: u8[>..] = [];
    let cnt_off = payload.len;
    vts_put_u32(payload, 0);
    vts_put_i64(payload, vts_shm_load_ms);
    vts_put_u32(payload, vts_measure_codes.len as u32);
    for c in vts_measure_codes { vts_put_u32(payload, c as u32); }
    var nrec: u32 = 0;
    var snap = VtsSnap {};
    for s in vts_shm_slots {
        if !vts_read_snap(s, snap) { continue; }
        nrec++;
        payload.push(snap.group as u8);
        vts_put_u32(payload, snap.key.len as u32);
        payload.append(snap.key[..]);
        vts_put_i64(payload, snap.last_ms);
        vts_put_i64(payload, snap.req);
        vts_put_i64(payload, snap.in_b);
        vts_put_i64(payload, snap.out_b);
        vts_put_i64(payload, snap.s1xx);
        vts_put_i64(payload, snap.s2xx);
        vts_put_i64(payload, snap.s3xx);
        vts_put_i64(payload, snap.s4xx);
        vts_put_i64(payload, snap.s5xx);
        vts_put_i64(payload, snap.req_ms);
        vts_put_i64(payload, snap.up_ms);
        vts_put_i64(payload, snap.c_miss);
        vts_put_i64(payload, snap.c_bypass);
        vts_put_i64(payload, snap.c_expired);
        vts_put_i64(payload, snap.c_stale);
        vts_put_i64(payload, snap.c_updating);
        vts_put_i64(payload, snap.c_revalidated);
        vts_put_i64(payload, snap.c_hit);
        vts_put_i64(payload, snap.c_scarce);
        vts_put_i64(payload, snap.c_max);
        vts_put_i64(payload, snap.c_used);
        vts_put_u32(payload, vts_shm_cur_sc_n as u32);
        let off = vts_slot_off(s);
        for k in vts_shm_cur_sc_n {
            vts_put_i64(payload, shm_load(vts_shm, off + VSO_STATUS + k * 8));
        }
        vts_put_u32(payload, snap.hreq_n as u32);
        for bi in snap.hreq_n {
            vts_put_i64(payload, snap.hreq_ms[bi]);
            vts_put_i64(payload, snap.hreq_cnt[bi]);
        }
        vts_put_u32(payload, snap.hup_n as u32);
        for bi in snap.hup_n {
            vts_put_i64(payload, snap.hup_ms[bi]);
            vts_put_i64(payload, snap.hup_cnt[bi]);
        }
    }
    payload[cnt_off] = (nrec & 0xff) as u8;
    payload[cnt_off + 1] = ((nrec >> 8) & 0xff) as u8;
    payload[cnt_off + 2] = ((nrec >> 16) & 0xff) as u8;
    payload[cnt_off + 3] = ((nrec >> 24) & 0xff) as u8;

    let crc = vts_crc32(payload[..]);
    var filebuf: u8[>..] = [];
    filebuf.append("NVTS");
    vts_put_u32(filebuf, 2); // format version 2
    vts_put_u32(filebuf, crc);
    vts_put_u32(filebuf, payload.len as u32);
    filebuf.append(payload[..]);

    let path = hs(vts_dump_file);
    var tmp: u8[>..] = [];
    format(tmp, path, ".tmp.", proc_getpid());
    let fd = io_open_trunc(tmp);
    if fd < 0 { return; }
    var off: i64 = 0;
    var ok = true;
    while off < filebuf.len {
        let w = io_write(fd, filebuf[off..]);
        if w <= 0 { ok = false; break; }
        off += w;
    }
    io_close(fd);
    if ok {
        let _ = hio_rename(tmp, path);
    } else {
        let _ = hio_unlink(tmp);
    }
}

fn vts_dump_restore() {
    if !vts_enable || !vts_dump || vts_shm < 0 || vts_dump_file.len == 0 { return; }
    if shm_cas(vts_shm, VTS_HDR_RESTORED, 0, 1) == 0 { return; }
    let path = hs(vts_dump_file);
    var raw: u8[>..] = [];
    var stage: i32 = 0;
    let rc = io_slurp(path, raw, stage);
    if rc < 0 || raw.len < 16 { return; }
    if raw[0..4] != "NVTS" { return; }
    let ver = vts_get_u32(raw, 4);
    if ver != 1 && ver != 2 { return; }
    let expect_crc = vts_get_u32(raw, 8);
    let plen = vts_get_u32(raw, 12) as i64;
    if 16 + plen != raw.len || plen < 12 { return; }
    let payload = raw[16..];
    if vts_crc32(payload) != expect_crc { return; }

    let nrec = vts_get_u32(payload, 0) as i64;
    var pos: i64 = 12; // skip nrec + load_ms
    var sc_match = true;
    if ver == 2 {
        if pos + 4 > payload.len { return; }
        let mcnt = vts_get_u32(payload, pos) as i64;
        pos += 4;
        if mcnt < 0 || mcnt > 600 || pos + mcnt * 4 > payload.len { return; }
        if mcnt != vts_measure_codes.len {
            sc_match = false;
            pos += mcnt * 4;
        } else {
            for i in mcnt {
                let c = vts_get_u32(payload, pos) as i64;
                pos += 4;
                if c != vts_measure_codes[i] { sc_match = false; }
            }
        }
    }
    for _ in nrec {
        if pos + 5 > payload.len { break; }
        let grp = payload[pos] as i64;
        pos++;
        let klen = vts_get_u32(payload, pos) as i64;
        pos += 4;
        if klen <= 0 || klen > VTS_KEY_MAX || pos + klen + 21 * 8 + 4 > payload.len { break; }
        let key = payload[pos..pos + klen];
        pos += klen;
        let last_ms = vts_get_i64(payload, pos); pos += 8;
        let req = vts_get_i64(payload, pos); pos += 8;
        let in_b = vts_get_i64(payload, pos); pos += 8;
        let out_b = vts_get_i64(payload, pos); pos += 8;
        let s1 = vts_get_i64(payload, pos); pos += 8;
        let s2 = vts_get_i64(payload, pos); pos += 8;
        let s3 = vts_get_i64(payload, pos); pos += 8;
        let s4 = vts_get_i64(payload, pos); pos += 8;
        let s5 = vts_get_i64(payload, pos); pos += 8;
        let req_ms = vts_get_i64(payload, pos); pos += 8;
        let up_ms = vts_get_i64(payload, pos); pos += 8;
        let cm = vts_get_i64(payload, pos); pos += 8;
        let cb = vts_get_i64(payload, pos); pos += 8;
        let ce = vts_get_i64(payload, pos); pos += 8;
        let cs = vts_get_i64(payload, pos); pos += 8;
        let cu = vts_get_i64(payload, pos); pos += 8;
        let cr = vts_get_i64(payload, pos); pos += 8;
        let ch = vts_get_i64(payload, pos); pos += 8;
        let csc = vts_get_i64(payload, pos); pos += 8;
        let cmax = vts_get_i64(payload, pos); pos += 8;
        let cused = vts_get_i64(payload, pos); pos += 8;
        let sc_n = vts_get_u32(payload, pos) as i64; pos += 4;
        if sc_n < 0 || sc_n > 601 || pos + sc_n * 8 > payload.len { break; }
        let sc_pos = pos;
        pos += sc_n * 8;

        var hrn: i64 = 0;
        var hr_pos: i64 = 0;
        var hun: i64 = 0;
        var hu_pos: i64 = 0;
        if ver == 2 {
            if pos + 4 > payload.len { break; }
            hrn = vts_get_u32(payload, pos) as i64; pos += 4;
            if hrn < 0 || hrn > VTS_BUCKET_MAX || pos + hrn * 16 > payload.len { break; }
            hr_pos = pos;
            pos += hrn * 16;
            if pos + 4 > payload.len { break; }
            hun = vts_get_u32(payload, pos) as i64; pos += 4;
            if hun < 0 || hun > VTS_BUCKET_MAX || pos + hun * 16 > payload.len { break; }
            hu_pos = pos;
            pos += hun * 16;
        }

        if grp < 0 || grp > 4 { continue; }
        var created = false;
        let slot = vts_get_or_create_slot(grp, key, 0, created);
        if slot >= 0 {
            let off = vts_slot_off(slot);
            if last_ms > 0 { vts_shm_store(vts_shm, off + VSO_LAST_MS, last_ms); }
            if req > 0 { shm_add(vts_shm, off + VSO_REQ, req); }
            if in_b > 0 { shm_add(vts_shm, off + VSO_IN, in_b); }
            if out_b > 0 { shm_add(vts_shm, off + VSO_OUT, out_b); }
            if s1 > 0 { shm_add(vts_shm, off + VSO_1XX, s1); }
            if s2 > 0 { shm_add(vts_shm, off + VSO_2XX, s2); }
            if s3 > 0 { shm_add(vts_shm, off + VSO_3XX, s3); }
            if s4 > 0 { shm_add(vts_shm, off + VSO_4XX, s4); }
            if s5 > 0 { shm_add(vts_shm, off + VSO_5XX, s5); }
            if req_ms > 0 { shm_add(vts_shm, off + VSO_REQ_MS, req_ms); }
            if up_ms > 0 { shm_add(vts_shm, off + VSO_UP_MS, up_ms); }
            if cm > 0 { shm_add(vts_shm, off + VSO_CMISS, cm); }
            if cb > 0 { shm_add(vts_shm, off + VSO_CBYP, cb); }
            if ce > 0 { shm_add(vts_shm, off + VSO_CEXP, ce); }
            if cs > 0 { shm_add(vts_shm, off + VSO_CSTALE, cs); }
            if cu > 0 { shm_add(vts_shm, off + VSO_CUPD, cu); }
            if cr > 0 { shm_add(vts_shm, off + VSO_CREV, cr); }
            if ch > 0 { shm_add(vts_shm, off + VSO_CHIT, ch); }
            if csc > 0 { shm_add(vts_shm, off + VSO_CSCARCE, csc); }
            if cmax > 0 { vts_shm_store(vts_shm, off + VSO_CMAX, cmax); }
            if cused > 0 { vts_shm_store(vts_shm, off + VSO_CUSED, cused); }
            if sc_match && sc_n == vts_shm_cur_sc_n {
                for k in sc_n {
                    let sv = vts_get_i64(payload, sc_pos + k * 8);
                    if sv > 0 { shm_add(vts_shm, off + VSO_STATUS + k * 8, sv); }
                }
            }
            if ver == 2 && hrn > 0 {
                var valid_hr = true;
                for bi in hrn {
                    if vts_get_i64(payload, hr_pos + bi * 16) <= 0 { valid_hr = false; break; }
                }
                if valid_hr {
                    for bi in hrn {
                        let bms = vts_get_i64(payload, hr_pos + bi * 16);
                        let bct = vts_get_i64(payload, hr_pos + bi * 16 + 8);
                        vts_shm_store(vts_shm, off + VSO_HREQ_MS + bi * 8, bms);
                        if bct > 0 { shm_add(vts_shm, off + VSO_HREQ_CNT + bi * 8, bct); }
                    }
                    vts_shm_store(vts_shm, off + VSO_HREQ_N, hrn);
                }
            }
            if ver == 2 && hun > 0 {
                var valid_hu = true;
                for bi in hun {
                    if vts_get_i64(payload, hu_pos + bi * 16) <= 0 { valid_hu = false; break; }
                }
                if valid_hu {
                    for bi in hun {
                        let bms = vts_get_i64(payload, hu_pos + bi * 16);
                        let bct = vts_get_i64(payload, hu_pos + bi * 16 + 8);
                        vts_shm_store(vts_shm, off + VSO_HUP_MS + bi * 8, bms);
                        if bct > 0 { shm_add(vts_shm, off + VSO_HUP_CNT + bi * 8, bct); }
                    }
                    vts_shm_store(vts_shm, off + VSO_HUP_N, hun);
                }
            }
        }
    }
    // Clear master's local lookup cache so workers forked afterward populate fresh hreq_n bounds.
    vts_wcache.clear();
    vts_wb.clear();
    vts_wb_dirty = false;
}

fn vts_worker_init(worker_idx: i64) {
    vts_worker_idx = worker_idx;
    vts_wcache.clear();
    vts_wb.clear();
    vts_wb_dirty = false;
    if !vts_enable || !vts_dump || vts_shm < 0 { return; }
    let per = if vts_dump_period_ms > 0 { vts_dump_period_ms } else { VTS_DEFAULT_DUMP_PERIOD_MS };
    vts_next_dump_mono = hio_mono_ms() + per;
}

fn vts_worker_exit() {
    vts_wb_flush_all();
    if !vts_enable || !vts_dump || vts_shm < 0 { return; }
    if vts_worker_idx == 0 {
        vts_dump_execute();
    }
}

fn vts_timer_wait(cur_ms: i32) -> i32 {
    if vts_wb_dirty { return 0; }
    if !vts_enable || !vts_dump || vts_shm < 0 || vts_worker_idx != 0 || vts_next_dump_mono <= 0 {
        return cur_ms;
    }
    var rem = vts_next_dump_mono - ht_mono;
    if rem < 0 { rem = 0; }
    if cur_ms < 0 || rem < cur_ms { return rem as i32; }
    return cur_ms;
}

fn vts_timer_tick(now_ms: i64) {
    if vts_wb_dirty { vts_wb_flush_all(); }
    if !vts_enable || !vts_dump || vts_shm < 0 || vts_worker_idx != 0 || vts_next_dump_mono <= 0 {
        return;
    }
    if now_ms >= vts_next_dump_mono {
        let per = if vts_dump_period_ms > 0 { vts_dump_period_ms } else { VTS_DEFAULT_DUMP_PERIOD_MS };
        vts_next_dump_mono = now_ms + per;
        vts_dump_execute();
    }
}
