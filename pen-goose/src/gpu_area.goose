// The light bind group contains a single read-only storage buffer for
// emitter records, two LTC tables and up to eight 32 by 32 projected images.
import std;
import packets;
import protocol;
import math_ext;
import ltc;
import gpu;
import gpu_wire;
import asset_data;

const AREA_LANES: i64 = 20;
const AREA_RECORDS: i64 = AREA_LANES*MAX_AREA_LIGHTS;
const AREA_COOKIES: i64 = 8;
const AREA_BYTES: i64 = 4*(AREA_RECORDS+2*LTC_LANES+4*32*32*AREA_COOKIES);

struct CookieSlot {
    image: u32 = 0,
    parameters: u32 = 0,
    group: u32 = 0,
}

struct AreaLights {
    data: u32 = 0,
    tables: bool = false,
    pack: u32 = 0,
    layout: u32 = 0,
    linear: u32 = 0,
    slots: CookieSlot[AREA_COOKIES] = [CookieSlot {};AREA_COOKIES],
}

fn area_cookie(g: GpuFrame&, a: AreaLights&, slot: i64, image: u32) {
    var entry = a.slots[slot];
    if entry.image == image { return; }
    if a.pack == 0 {
        a.layout = g_id(g);
        g_words(g,[G_LAYOUT,a.layout,4,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_IMAGE,G_D2,0,
                   2,G_CS,G_BIND_SAMPLER,0,0,3,G_CS,G_BIND_MUTABLE,0,0]);
        a.linear = g_sampler(g,1,2,1,0);
        let shader = g_shader(g,embed_file("../out/pack-cookie.wgsl"));
        a.pack = g_compute(g,shader,"main",[a.layout]);
    }
    if entry.parameters == 0 {
        entry.parameters = g_buffer(g,16,G_BUF_UNIFORM);
        g_words(g,[G_UPLOAD,entry.parameters,0,16,slot as u32,0,0,0]);
        entry.group = g_id(g);
    }
    entry.image = image;
    g_bind(g,entry.group,a.layout,[entry.parameters,image,a.linear,a.data]);
    g_words(g,[G_DISPATCH,a.pack,1,entry.group,4,4,1]);
    a.slots[slot] = entry;
}

fn area_record(out: f32[:], light: const f32[:], slot: i64) {
    let kind = light[LANE_AREA_LIGHT_KIND];
    let w = light[LANE_AREA_LIGHT_WIDTH];
    let h = light[LANE_AREA_LIGHT_HEIGHT];
    let power = light[LANE_AREA_LIGHT_INTENSITY];
    for i in 3 {
        out[i] = light[LANE_AREA_LIGHT_POSITION+i];
        out[4+i] = light[LANE_AREA_LIGHT_RIGHT+i];
        out[8+i] = light[LANE_AREA_LIGHT_UP+i];
        out[12+i] = max(0.0,light[LANE_AREA_LIGHT_COLOR+i]*power);
    }
    out[3] = kind;
    out[7] = max(0.01,w*0.5);
    out[11] = max(0.01,h*0.5);
    out[15] = max(0.1,light[LANE_AREA_LIGHT_RANGE]);
    out[16] = light[LANE_AREA_LIGHT_TWO_SIDED];
    out[17] = slot as f32;
    out[18] = 0.02;
    out[19] = 1.0;
    if kind == 1.0 {
        out[11] = out[7];
    } else if kind == 2.0 {
        out[11] = max(0.01,h);
        out[16] = 1.0;
    } else if kind == 3.0 {
        out[7] = clamp_f32(w,0.05,4.0);
        out[11] = clamp_f32(w/max(0.01,h),0.1,10.0);
        out[16] = 0.0;
        out[18] = 0.05;
        out[19] = out[7];
    }
}

fn area_upload<Flush>(g: GpuFrame&, a: AreaLights&, dir: const u8[:], assets: const AssetStore&,
                      p: const f32[:], lay: const PacketLayout&) {
    let n = p[HDR_AREA_LIGHT_COUNT] as! i64;
    if n == 0 { return; }
    if !a.tables {
        var table: f32[>..] = [];
        ltc_tables(table);
        g_upload(g,a.data,(AREA_RECORDS*4) as u32,bytes_of(table[..]));
        a.tables = true;
    }
    var used: i64 = 0;
    var data: f32[AREA_RECORDS] = [0.0;AREA_RECORDS];
    for i in n {
        let at = lay.area_start+i*AREA_LIGHT_FLOATS;
        let light = p[at..at+AREA_LIGHT_FLOATS];
        let mat = (light[LANE_AREA_LIGHT_COOKIE_MATERIAL] as! i64)-1;
        var slot: i64 = -1;
        if light[LANE_AREA_LIGHT_KIND] == 3.0 && mat >= 0 && mat < assets.materials.len && !g.loading_assets {
            let key = assets.materials[mat].texture_id;
            let image = g_material_image<Flush>(g,dir,assets,key,0);
            if image != 0 {
                for j in used {
                    if a.slots[j].image == image { slot = j; break; }
                }
                if slot < 0 && used < AREA_COOKIES {
                    slot = used;
                    used += 1;
                    area_cookie(g,a,slot,image);
                }
            }
        }
        area_record(data[i*AREA_LANES..(i+1)*AREA_LANES],light,slot);
    }
    g_upload(g,a.data,0,bytes_of(data[..n*AREA_LANES]));
}
