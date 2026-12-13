// glTF 2.0 (.gltf and .glb) importer exporting Pen .mesh.json, .material.json,
// and NAME.import.json manifests (`pen gltf FILE [--out DIR]`).
import std;
import os;
import json;
import base64;
import binary;
import protocol;
import text_util;
import assets;

fn gltf_r_u16(b: const u8[:], off: i64) -> u32 {
    return (b[off] as u32) | ((b[off + 1] as u32) << 8);
}

fn gltf_r_u32(b: const u8[:], off: i64) -> u32 {
    return (b[off] as u32) |
           ((b[off + 1] as u32) << 8) |
           ((b[off + 2] as u32) << 16) |
           ((b[off + 3] as u32) << 24);
}

fn gltf_r_f32(b: const u8[:], off: i64) -> f32 {
    return binary::f32_of_bits(gltf_r_u32(b, off));
}

fn json_get_i64(obj: const json::Node&, key: const u8[:], def_val: i64) -> i64 {
    let m = json::member(obj, key);
    if !m { return def_val; }
    let v, ok = json::as_i64(m);
    if !ok { return def_val; }
    return v;
}

fn json_nth(arr: const json::Node&, index: i64) -> json::Node? {
    var cur .= arr.first;
    var i: i64 = 0;
    while cur {
        if i == index { return cur; }
        cur .= cur.next;
        i += 1;
    }
    return null;
}

struct AccInfo {
    valid: bool,
    buf_idx: i64,
    byte_off: i64,
    byte_stride: i64,
    comp_type: i64,
    count: i64,
    elem_comps: i64,
}

fn read_accessor_info(root: const json::Node&, acc_idx: i64) -> AccInfo {
    var info = AccInfo { valid: false, buf_idx: 0, byte_off: 0, byte_stride: 0, comp_type: 0, count: 0, elem_comps: 0 };
    let accs = json::member(root, "accessors");
    let bvs = json::member(root, "bufferViews");
    if !accs || !bvs { return info; }
    let acc = json_nth(accs, acc_idx);
    if !acc { return info; }
    let bv_idx = json_get_i64(acc, "bufferView", -1);
    if bv_idx < 0 { return info; }
    let bv = json_nth(bvs, bv_idx);
    if !bv { return info; }
    let buf_idx = json_get_i64(bv, "buffer", 0);
    let bv_off = json_get_i64(bv, "byteOffset", 0);
    let acc_off = json_get_i64(acc, "byteOffset", 0);
    let stride = json_get_i64(bv, "byteStride", 0);
    let comp = json_get_i64(acc, "componentType", 0);
    let count = json_get_i64(acc, "count", 0);
    let tnode = json::member(acc, "type");
    var comps: i64 = 1;
    if tnode {
        let ts, ok = json::as_string(tnode);
        if ok {
            if str_eq(ts, "VEC2") { comps = 2; }
            else if str_eq(ts, "VEC3") { comps = 3; }
            else if str_eq(ts, "VEC4") { comps = 4; }
            else if str_eq(ts, "SCALAR") { comps = 1; }
        }
    }
    info.valid = true;
    info.buf_idx = buf_idx;
    info.byte_off = bv_off + acc_off;
    info.byte_stride = stride;
    info.comp_type = comp;
    info.count = count;
    info.elem_comps = comps;
    return info;
}

fn import_gltf_file(file_path: const u8[:], out_dir: const u8[:], err_out: u8[>..]&) -> bool {
    var raw: u8[>..] = [];
    if !read_file(file_path, raw) {
        err_out.append("cannot read glTF file: ");
        err_out.append(file_path);
        return false;
    }

    var json_slice_start: i64 = 0;
    var json_slice_end: i64 = raw.len;
    var bin_chunk_start: i64 = 0;
    var bin_chunk_len: i64 = 0;
    var is_glb = false;

    if raw.len >= 20 && raw[0] == 'g' && raw[1] == 'l' && raw[2] == 'T' && raw[3] == 'F' {
        is_glb = true;
        let ver = gltf_r_u32(raw, 4);
        if ver != 2 {
            err_out.append("unsupported GLB version");
            return false;
        }
        var pos: i64 = 12;
        var found_json = false;
        while pos + 8 <= raw.len {
            let clen = gltf_r_u32(raw, pos) as i64;
            let ctype = gltf_r_u32(raw, pos + 4);
            pos += 8;
            if pos + clen > raw.len { break; }
            if ctype == 0x4E4F534A { // JSON
                json_slice_start = pos;
                json_slice_end = pos + clen;
                found_json = true;
            } else if ctype == 0x004E4942 { // BIN
                bin_chunk_start = pos;
                bin_chunk_len = clen;
            }
            pos += clen;
        }
        if !found_json {
            err_out.append("GLB missing JSON chunk");
            return false;
        }
    }

    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    let root, perr = json::parse(raw[json_slice_start..json_slice_end], doc, dec);
    if !root || !json_is_obj(root) {
        err_out.append("invalid glTF JSON: ");
        err_out.append(perr);
        return false;
    }

    // Load buffer 0 (GLB BIN chunk, base64 data URI, or external .bin file).
    var buf0: u8[>..] = [];
    if is_glb && bin_chunk_len > 0 {
        buf0.append(raw[bin_chunk_start..bin_chunk_start + bin_chunk_len]);
    } else {
        let bufs = json::member(root, "buffers");
        if bufs && json_is_arr(bufs) {
            let b0 = json_nth(bufs, 0);
            if b0 {
                let unode = json::member(b0, "uri");
                if unode {
                    let uri, uok = json::as_string(unode);
                    if uok {
                        if starts_with(uri, "data:") {
                            var comma: i64 = -1;
                            for i in uri.len { if uri[i] == ',' { comma = i; break; } }
                            if comma >= 0 {
                                let _ = base64::decode(buf0, uri[comma + 1..uri.len]);
                            }
                        } else {
                            var bp: u8[>..] = [];
                            path_join(path_dir(file_path), uri, bp);
                            let _ = read_file(bp, buf0);
                        }
                    }
                }
            }
        }
    }

    let _ = make_dir(out_dir);
    let stem = path_stem(file_path);

    var manifest: u8[>..] = [];
    manifest.append("{\n  \"source\": ");
    json::format_string(manifest, file_path);
    manifest.append(",\n  \"meshes\": [");

    var mesh_written: i64 = 0;
    let meshes = json::member(root, "meshes");
    if meshes && json_is_arr(meshes) {
        var mcur .= meshes.first;
        var m_idx: i64 = 0;
        while mcur {
            let prims = json::member(mcur, "primitives");
            if prims && json_is_arr(prims) {
                var pcur .= prims.first;
                var p_idx: i64 = 0;
                while pcur {
                    let attrs = json::member(pcur, "attributes");
                    if attrs && json_is_obj(attrs) {
                        let pos_acc_i = json_get_i64(attrs, "POSITION", -1);
                        if pos_acc_i >= 0 {
                            let pinfo = read_accessor_info(root, pos_acc_i);
                            if pinfo.valid && pinfo.comp_type == 5126 && pinfo.elem_comps == 3 {
                                let pstride = if pinfo.byte_stride > 0 { pinfo.byte_stride } else { 12 };
                                var mj: u8[>..] = [];
                                mj.append("{\n  \"positions\": [");
                                for vi in pinfo.count {
                                    let off = pinfo.byte_off + vi * pstride;
                                    if off + 12 <= buf0.len {
                                        if vi > 0 { mj.append(", "); }
                                        json::format_number(mj, gltf_r_f32(buf0, off) as f64);
                                        mj.append(", ");
                                        json::format_number(mj, gltf_r_f32(buf0, off + 4) as f64);
                                        mj.append(", ");
                                        json::format_number(mj, gltf_r_f32(buf0, off + 8) as f64);
                                    }
                                }
                                mj.append("],\n  \"normals\": [");
                                let norm_acc_i = json_get_i64(attrs, "NORMAL", -1);
                                let ninfo = if norm_acc_i >= 0 { read_accessor_info(root, norm_acc_i) } else { AccInfo { valid: false, buf_idx: 0, byte_off: 0, byte_stride: 0, comp_type: 0, count: 0, elem_comps: 0 } };
                                for vi in pinfo.count {
                                    if vi > 0 { mj.append(", "); }
                                    if ninfo.valid && ninfo.comp_type == 5126 && vi < ninfo.count {
                                        let nstride = if ninfo.byte_stride > 0 { ninfo.byte_stride } else { 12 };
                                        let off = ninfo.byte_off + vi * nstride;
                                        if off + 12 <= buf0.len {
                                            json::format_number(mj, gltf_r_f32(buf0, off) as f64);
                                            mj.append(", ");
                                            json::format_number(mj, gltf_r_f32(buf0, off + 4) as f64);
                                            mj.append(", ");
                                            json::format_number(mj, gltf_r_f32(buf0, off + 8) as f64);
                                        } else {
                                            mj.append("0, 1, 0");
                                        }
                                    } else {
                                        mj.append("0, 1, 0");
                                    }
                                }
                                mj.append("],\n  \"uvs\": [");
                                let uv_acc_i = json_get_i64(attrs, "TEXCOORD_0", -1);
                                let uinfo = if uv_acc_i >= 0 { read_accessor_info(root, uv_acc_i) } else { AccInfo { valid: false, buf_idx: 0, byte_off: 0, byte_stride: 0, comp_type: 0, count: 0, elem_comps: 0 } };
                                for vi in pinfo.count {
                                    if vi > 0 { mj.append(", "); }
                                    if uinfo.valid && uinfo.comp_type == 5126 && vi < uinfo.count {
                                        let ustride = if uinfo.byte_stride > 0 { uinfo.byte_stride } else { 8 };
                                        let off = uinfo.byte_off + vi * ustride;
                                        if off + 8 <= buf0.len {
                                            json::format_number(mj, gltf_r_f32(buf0, off) as f64);
                                            mj.append(", ");
                                            json::format_number(mj, gltf_r_f32(buf0, off + 4) as f64);
                                        } else {
                                            mj.append("0, 0");
                                        }
                                    } else {
                                        mj.append("0, 0");
                                    }
                                }
                                mj.append("],\n  \"indices\": [");
                                let idx_acc_i = json_get_i64(pcur, "indices", -1);
                                if idx_acc_i >= 0 {
                                    let iinfo = read_accessor_info(root, idx_acc_i);
                                    if iinfo.valid {
                                        for ii in iinfo.count {
                                            if ii > 0 { mj.append(", "); }
                                            var iv: i64 = 0;
                                            if iinfo.comp_type == 5121 {
                                                let off = iinfo.byte_off + ii;
                                                if off < buf0.len { iv = buf0[off] as i64; }
                                            } else if iinfo.comp_type == 5123 {
                                                let off = iinfo.byte_off + ii * 2;
                                                if off + 2 <= buf0.len { iv = gltf_r_u16(buf0, off) as i64; }
                                            } else if iinfo.comp_type == 5125 {
                                                let off = iinfo.byte_off + ii * 4;
                                                if off + 4 <= buf0.len { iv = gltf_r_u32(buf0, off) as i64; }
                                            }
                                            json::format_int(mj, iv);
                                        }
                                    }
                                } else {
                                    for ii in pinfo.count {
                                        if ii > 0 { mj.append(", "); }
                                        json::format_int(mj, ii);
                                    }
                                }
                                mj.append("]\n}\n");

                                var fname: u8[>..] = [];
                                format(fname, stem, "_", m_idx, "_", p_idx, ".mesh.json");
                                var fpath: u8[>..] = [];
                                path_join(out_dir, fname, fpath);
                                if !write_file(fpath, mj) {
                                    err_out.append("cannot write ");
                                    err_out.append(fpath);
                                    return false;
                                }
                                if mesh_written > 0 { manifest.append(", "); }
                                json::format_string(manifest, fname);
                                mesh_written += 1;
                            }
                        }
                    }
                    pcur .= pcur.next;
                    p_idx += 1;
                }
            }
            mcur .= mcur.next;
            m_idx += 1;
        }
    }

    manifest.append("],\n  \"materials\": [");
    var mat_written: i64 = 0;
    let mats = json::member(root, "materials");
    if mats && json_is_arr(mats) {
        var cur .= mats.first;
        var mi: i64 = 0;
        while cur {
            var r = 1.0; var g = 1.0; var b = 1.0; var a = 1.0;
            let pbr = json::member(cur, "pbrMetallicRoughness");
            if pbr {
                let bc = json::member(pbr, "baseColorFactor");
                if bc && json_is_arr(bc) {
                    var comps: f32[>..] = [];
                    if json_read_f32_array(bc, comps) && comps.len >= 4 {
                        r = comps[0]; g = comps[1]; b = comps[2]; a = comps[3];
                    }
                }
            }
            var matj: u8[>..] = [];
            matj.append("{\n  \"shader\": \"lit.wgsl\",\n  \"color\": [");
            json::format_number(matj, r); matj.append(", ");
            json::format_number(matj, g); matj.append(", ");
            json::format_number(matj, b); matj.append(", ");
            json::format_number(matj, a);
            matj.append("],\n  \"lighting\": \"lit\"\n}\n");
            var mname: u8[>..] = [];
            format(mname, stem, "_", mi, ".material.json");
            var mpath: u8[>..] = [];
            path_join(out_dir, mname, mpath);
            let _ = write_file(mpath, matj);
            if mat_written > 0 { manifest.append(", "); }
            json::format_string(manifest, mname);
            mat_written += 1;
            cur .= cur.next;
            mi += 1;
        }
    }
    manifest.append("]\n}\n");

    var imp_name: u8[>..] = [];
    format(imp_name, stem, ".import.json");
    var imp_path: u8[>..] = [];
    path_join(out_dir, imp_name, imp_path);
    if !write_file(imp_path, manifest) {
        err_out.append("cannot write import manifest");
        return false;
    }
    print("imported ", file_path, ": ", mesh_written, " mesh(es), ", mat_written, " material(s) -> ", imp_path);
    return true;
}
