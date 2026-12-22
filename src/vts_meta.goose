// Copyright 2026 The naati-mod-vts Authors
// SPDX-License-Identifier: Apache-2.0
// Lightweight directive schema metadata for naati-mod-vts (vozlt/nginx-module-vts v0.2.7).
import core.ext_api;

let VTS_MTYPE_HTTP: u8 = 4;

let VTS_MAIN: u32 = 0x02000000;
let VTS_SRV:  u32 = 0x04000000;
let VTS_LOC:  u32 = 0x08000000;
let VTS_LIF:  u32 = 0x40000000;

let VTS_NOARGS: u32 = 0x00000001;
let VTS_TAKE1:  u32 = 0x00000002;
let VTS_TAKE2:  u32 = 0x00000004;
let VTS_TAKE3:  u32 = 0x00000008;
let VTS_FLAG:   u32 = 0x00000200;
let VTS_ANY:    u32 = 0x00000400;
let VTS_1MORE:  u32 = 0x00000800;

let VTS_MSL: u32 = VTS_MAIN | VTS_SRV | VTS_LOC;
let VTS_SL:  u32 = VTS_SRV | VTS_LOC;

struct VtsDirSpec { name: u8[..48], flags: u32 }

const VTS_DIRS = [
    VtsDirSpec { name: "vhost_traffic_status",                         flags: VTS_MSL | VTS_FLAG },
    VtsDirSpec { name: "vhost_traffic_status_filter",                  flags: VTS_MSL | VTS_FLAG },
    VtsDirSpec { name: "vhost_traffic_status_filter_by_host",          flags: VTS_MSL | VTS_FLAG },
    VtsDirSpec { name: "vhost_traffic_status_filter_check_duplicate",  flags: VTS_MSL | VTS_FLAG },
    VtsDirSpec { name: "vhost_traffic_status_filter_by_set_key",       flags: VTS_MSL | VTS_TAKE1 | VTS_TAKE2 },
    VtsDirSpec { name: "vhost_traffic_status_filter_max_node",         flags: VTS_MAIN | VTS_1MORE },
    VtsDirSpec { name: "vhost_traffic_status_limit",                   flags: VTS_MSL | VTS_FLAG },
    VtsDirSpec { name: "vhost_traffic_status_limit_check_duplicate",   flags: VTS_MSL | VTS_FLAG },
    VtsDirSpec { name: "vhost_traffic_status_limit_traffic",           flags: VTS_MSL | VTS_TAKE1 | VTS_TAKE2 },
    VtsDirSpec { name: "vhost_traffic_status_limit_traffic_by_set_key",flags: VTS_MSL | VTS_TAKE2 | VTS_TAKE3 },
    VtsDirSpec { name: "vhost_traffic_status_zone",                    flags: VTS_MAIN | VTS_NOARGS | VTS_TAKE1 },
    VtsDirSpec { name: "vhost_traffic_status_measure_status_codes",    flags: VTS_MAIN | VTS_ANY },
    VtsDirSpec { name: "vhost_traffic_status_dump",                    flags: VTS_MAIN | VTS_TAKE1 | VTS_TAKE2 },
    VtsDirSpec { name: "vhost_traffic_status_display",                 flags: VTS_SL | VTS_NOARGS | VTS_TAKE1 },
    VtsDirSpec { name: "vhost_traffic_status_display_format",          flags: VTS_SL | VTS_TAKE1 },
    VtsDirSpec { name: "vhost_traffic_status_display_jsonp",           flags: VTS_SL | VTS_TAKE1 },
    VtsDirSpec { name: "vhost_traffic_status_display_sum_key",         flags: VTS_SL | VTS_TAKE1 },
    VtsDirSpec { name: "vhost_traffic_status_set_by_filter",           flags: VTS_MSL | VTS_LIF | VTS_TAKE2 },
    VtsDirSpec { name: "vhost_traffic_status_average_method",          flags: VTS_MSL | VTS_TAKE1 | VTS_TAKE2 },
    VtsDirSpec { name: "vhost_traffic_status_histogram_buckets",       flags: VTS_MSL | VTS_1MORE },
    VtsDirSpec { name: "vhost_traffic_status_bypass_limit",            flags: VTS_MSL | VTS_FLAG },
    VtsDirSpec { name: "vhost_traffic_status_bypass_stats",            flags: VTS_MSL | VTS_FLAG },
    VtsDirSpec { name: "vhost_traffic_status_stats_by_upstream",       flags: VTS_MAIN | VTS_FLAG },
    VtsDirSpec { name: "vhost_traffic_status_ignore_status",           flags: VTS_MSL | VTS_1MORE },
];

let VTS_DIR_BASE: i32 = EXT_DIR_BASE;

fn vts_find_directive(name: const u8[:], cur_cmd: u32, cur_mtype: u8, out_flags: u32&, out_mtype: u8&, out_dir: i32&, found: bool&) -> bool {
    for d, i in VTS_DIRS {
        if !(d.name[..] == name) { continue; }
        found = true;
        if cur_mtype != VTS_MTYPE_HTTP { continue; }
        if (d.flags & cur_cmd) == 0 { continue; }
        out_flags = d.flags;
        out_mtype = VTS_MTYPE_HTTP;
        out_dir = VTS_DIR_BASE + (i as i32);
        return true;
    }
    return false;
}
