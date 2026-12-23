// Catalog edits are scoped to one build. The original bindings and the
// per-key revisions refer only to offsets in that build's catalog pool.
import std;
import os;
import json;
import json_parse;
import assets;
import asset_data;
import geometry;
import packets;
import protocol;
import text_util;
import material_panel;
import material_checks;
import launcher;

struct AssetVersion {
    kind: i64,
    key: StrSpan,
    revision: i64 = 1,
    state: i64 = -1,
    values: f32[8] = [0.0;8],
}

struct OriginalAsset {
    kind: i64,
    index: i64,
    key: StrSpan,
}

root struct DeveloperAssets {
    dir: u8[>..] = [],
    originals: OriginalAsset[>..] = [],
    versions: AssetVersion[>..] = [],
    rebound: bool = false,
    changed: bool = false,
}

fn editor_file(a: const DeveloperAssets&, name: const u8[:], out: u8[>..]&) -> bool {
    if !safe_relative(name) { return false; }
    var root: u8[>..] = [];
    return resolve_path(a.dir,root) && resolve_path(str(a.dir,"/",name),out) &&
           within_root(out,root) && file_exists(out);
}

fn editor_version(a: DeveloperAssets&, cat: const Catalog&, kind: i64, key: StrSpan) -> i64 {
    for version,i in a.versions {
        if version.kind == kind && catalog_str(cat,version.key) == catalog_str(cat,key) { return i; }
    }
    a.versions.push(AssetVersion {kind:kind,key:key});
    return a.versions.len-1;
}

// The mesh store is lazy. Check one file at a time for the inspector so
// opening a panel doesn't make an entire catalog resident in the scene.
fn editor_ready(dir: const u8[:], key: const u8[:], version: AssetVersion&) -> bool {
    var raw: u8[>..] = [];
    if !safe_relative(key) || !read_file(str(dir,"/",key),raw) { return false; }
    if version.kind == DEVTOOLS_ASSET_MESH {
        var probe = AssetStore {};
        reset_geometry(probe,1);
        return read_mesh(raw,probe,0);
    }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    var why: u8[>..] = [];
    let root,_ = parse_json(raw,doc,decoded);
    if !inspect_material(root,why) { return false; }
    version.values = [0.0;8];
    material_values(root,"color",version.values[..4]);
    material_values(root,"instanceParameters",version.values[4..]);
    return true;
}

fn editor_check(a: DeveloperAssets&, cat: const Catalog&, at: i64) {
    let name = catalog_str(cat,a.versions[at].key);
    if editor_ready(a.dir,name,a.versions[at]) {
        a.versions[at].state = DEVTOOLS_ASSET_STATE_READY;
    } else if a.versions[at].state != DEVTOOLS_ASSET_STATE_READY {
        a.versions[at].state = DEVTOOLS_ASSET_STATE_FAILED;
    }
}

// These eight lanes are part of the draw uniforms. Leave meshes, shader
// pipelines, elapsed time and camera history alone when only numbers change.
// A failed revision retains the last valid values, even across a swap.
fn editor_apply(a: DeveloperAssets&, cat: const Catalog&, store: AssetStore&) {
    for version in a.versions {
        if version.kind != DEVTOOLS_ASSET_MATERIAL || version.state != DEVTOOLS_ASSET_STATE_READY { continue; }
        let name = catalog_str(cat,version.key);
        for span,i in cat.materials {
            if catalog_str(cat,span) != name { continue; }
            let v = version.values;
            store.materials[i].r = v[0];
            store.materials[i].g = v[1];
            store.materials[i].b = v[2];
            store.materials[i].a = v[3];
            for j in 4 { store.materials[i].parameters[j] = v[4+j]; }
        }
    }
    a.changed = false;
    a.rebound = false;
}

fn editor_entries(a: DeveloperAssets&, cat: const Catalog&, kind: i64, list: const StrSpan[:],
                  reply: f32[>..]&) -> bool {
    for key in list {
        if kind == DEVTOOLS_ASSET_SOUND {
            reply.push(DEVTOOLS_ASSET_STATE_UNUSED as f32);
            reply.push(0.0);
        } else {
            let at = editor_version(a,cat,kind,key);
            if a.versions[at].state < 0 { editor_check(a,cat,at); }
            reply.push(a.versions[at].state as f32);
            reply.push(a.versions[at].revision as f32);
        }
        panel_codes(catalog_str(cat,key),reply);
        if reply.len > MAX_SERVICE_DATA+4 { return false; }
    }
    reply[2] = list.len as f32;
    return true;
}

fn editor_swap(a: DeveloperAssets&, cat: Catalog&, kind: i64, entries: StrSpan[>..]&, index: i64,
               codes: const f32[:], log: u8[>..]&) -> bool {
    if index >= entries.len { return false; }
    var name: u8[>..] = [];
    codepoints_to_utf8(codes,name);
    var file: u8[>..] = [];
    if name.len > 0 && !editor_file(a,name,file) {
        format(log,"swap: there is no asset ",name," in ",a.dir);
        return false;
    }
    var own = entries[index];
    var saved = false;
    for old in a.originals {
        if old.kind == kind && old.index == index { own = old.key; saved = true; break; }
    }
    if !saved { a.originals.push(OriginalAsset {kind,index,own}); }
    var drawn = own;
    if name.len > 0 && name[..] != catalog_str(cat,own) {
        drawn.len = -1;
        for version in a.versions {
            if version.kind == kind && catalog_str(cat,version.key) == name[..] { drawn = version.key; break; }
        }
        if drawn.len < 0 {
            drawn = catalog_push_str(cat,name);
            let _ = editor_version(a,cat,kind,drawn);
        }
        format(log,"swap: ",catalog_str(cat,own)," draws from ",name," until the next build");
    } else { format(log,"swap: ",catalog_str(cat,own)," is its own again"); }
    if catalog_str(cat,entries[index]) != catalog_str(cat,drawn) {
        entries[index] = drawn;
        if kind == DEVTOOLS_ASSET_SOUND { cat.revision += 1; }
        else { a.rebound = true; }
    }
    return true;
}

fn editor_request(a: DeveloperAssets&, cat: Catalog&, op: i64, request: const f32[:],
                  reply: f32[>..]&, log: u8[>..]&) -> bool {
    let first,ok = whole_nonneg(request[3]);
    let second,valid = whole_nonneg(request[4]);
    if !ok { return false; }
    if op == DEVTOOLS_OP_MATERIAL || op == DEVTOOLS_OP_MATERIAL_SET {
        let write = op == DEVTOOLS_OP_MATERIAL_SET;
        if first >= cat.materials.len || (write && !valid) { return false; }
        let key = cat.materials[first];
        let name = catalog_str(cat,key);
        var file: u8[>..] = [];
        let at = editor_version(a,cat,DEVTOOLS_ASSET_MATERIAL,key);
        if write && a.versions[at].state < 0 { editor_check(a,cat,at); }
        if !editor_file(a,name,file) || !panel_edit(file,if write { second } else { -1 },request[5],reply) {
            format(log,name,if write { ": cannot edit material" } else { ": cannot read material" });
            return false;
        }
        if write {
            a.versions[at].revision += 1;
            editor_check(a,cat,at);
            a.changed = true;
        }
        return true;
    }
    if first >= DEVTOOLS_ASSET_COUNT { return false; }
    var entries: StrSpan[>..]& = cat.meshes;
    if first == DEVTOOLS_ASSET_MATERIAL { entries .= cat.materials; }
    if first == DEVTOOLS_ASSET_SOUND { entries .= cat.sounds; }
    if op == DEVTOOLS_OP_ASSETS { return editor_entries(a,cat,first,entries,reply); }
    return valid && editor_swap(a,cat,first,entries,second,request[8..],log);
}
