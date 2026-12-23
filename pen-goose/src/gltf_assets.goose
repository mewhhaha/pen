// Plan a complete import before publishing files. References use offsets
// in owned buffers so no borrowed JSON fields survive an import.
import std;
import os;
import json;
import json_parse;
import gltf_data;
import protocol;
import text_util;
import assets;
import globs;
import math_ext;
import texture;
import png;

struct GlFile {
    key: StrSpan, content: StrSpan, material: i64 = -2, image: i64 = -1,
}

struct GlMeshRef { mesh: i64, material: i64, morphs: i64 = 0, joints: i64 = 0, instances: StrSpan = StrSpan {0,0}, vat: i64 = -1 }

struct GlPlacement {
    index: i64, parent: i64,
    world: Mat4, transform: f32[10] = [0.0,0.0,0.0,0.0,0.0,0.0,1.0,1.0,1.0,1.0],
    first: i64 = 0, count: i64 = 0, node: i64 = -1,
    points: StrSpan = StrSpan {0,0},
    half: f32[3] = [0.5;3],
}

struct GlChannel { target: i64, morphs: i64, data: StrSpan }
struct GlClip { header: StrSpan, channels: StrSpan, duration: f32 }

root struct GlImport {
    root_scale: f32 = 1.0, vat_fps: f32 = 0.0, vat_shader: u8[>..] = [],
    instances: u8[>..] = [],
    animation: u8[>..] = [], clip_names: u8[>..] = [],
    channels: GlChannel[>..] = [], animations: GlClip[>..] = [],
    directory: u8[>..] = [], prefix: u8[>..] = [], shader: u8[>..] = [],
    names: u8[>..] = [], content: u8[>..] = [], files: GlFile[>..] = [],
    placements: GlPlacement[>..] = [], meshes: GlMeshRef[>..] = [],
    points: f32[>..] = [], primitives: i64 = 0,
    lights: u8[>..] = [], clips: u8[>..] = [],
    scene: u8[>..] = [], node_count: i64 = 0, colliders: i64 = 0, groups: i64 = 0,
}

fn gl_key(s: const GlImport&, id: i64) -> const u8[:] {
    let k = s.files[id].key;
    return s.names[k.start..k.start+k.len];
}

fn gl_add(s: GlImport&, label: const u8[:], ext: const u8[:], bytes: const u8[:]) -> i64 {
    var name: u8[>..] = [];
    name.append(s.prefix);
    if label.len > 0 { name.push('_'); gl_label(name,label); }
    let stem = name.len;
    name.append(ext);
    var counter: i64 = 1;
    while true {
        var found = false;
        for i in s.files.len { if gl_key(s,i) == name[..] { found = true; break; } }
        if !found { break; }
        counter += 1;
        name.resize(stem,0); name.push('_'); format(name,counter); name.append(ext);
    }
    let id = s.files.len;
    s.files.push(GlFile { key: StrSpan {s.names.len,name.len}, content: StrSpan {s.content.len,bytes.len} });
    s.names.append(name);
    s.content.append(bytes);
    return id;
}

fn gl_store(path: const u8[:], data: const u8[:]) -> bool {
    var old: u8[>..] = [];
    return (read_file(path,old) && old[..] == data) || write_file_atomic(path,data);
}

fn gl_asset_list(s: const GlImport&, out: u8[>..]&, images: bool) {
    var comma = false;
    for file,i in s.files {
        if (images && file.image < 0) || (!images && file.material == -2) { continue; }
        if comma { out.push(','); }
        json::format_string(out,gl_key(s,i));
        comma = true;
    }
}

fn gl_mesh_ref(s: const GlImport&, m: GlMeshRef, out: u8[>..]&) {
    out.append("{\"mesh\":"); json::format_string(out,gl_key(s,m.mesh));
    out.append(",\"material\":"); json::format_string(out,gl_key(s,m.material));
}

fn gl_publish(s: const GlImport&, source: const u8[:], dir: const u8[:]) -> bool {
    if !ensure_directory(dir) { return false; }
    var files = PathSet {};
    for f,i in s.files {
        let name = gl_key(s,i);
        add_path(files,name);
        if !gl_store(str(dir,"/",name),s.content[f.content.start..f.content.start+f.content.len]) { return false; }
    }
    for m in s.meshes {
        if m.vat < 0 { continue; }
        let shader = str(dir,"/",s.vat_shader);
        if !file_exists(shader) {
            if !ensure_directory(path_dir(shader)) || !gl_store(shader,embed_file("../../crates/pen-gltf/src/vat.wgsl")) { return false; }
        }
        break;
    }
    sort_paths(files);
    var manifest: u8[>..] = [];
    manifest.append("{\"source\":"); json::format_string(manifest,source);
    manifest.append(",\"meshes\":[");
    for m,i in s.meshes {
        if i > 0 { manifest.push(','); }
        gl_mesh_ref(s,m,manifest);
        manifest.append(",\"joints\":"); format(manifest,m.joints);
        if m.vat >= 0 { manifest.append(",\"vat\":"); json::format_string(manifest,gl_key(s,m.vat)); }
        if m.instances.len > 0 {
            manifest.append(",\"instances\":");
            manifest.append(s.instances[m.instances.start..m.instances.start+m.instances.len]);
        }
        if m.morphs > 0 { manifest.append(",\"morph_targets\":"); format(manifest,m.morphs); }
        manifest.push('}');
    }
    manifest.append("],\"materials\":["); gl_asset_list(s,manifest,false);
    manifest.append("],\"images\":["); gl_asset_list(s,manifest,true);
    manifest.append("],\"clips\":["); manifest.append(s.clips);
    if s.lights.len > 0 { manifest.append("],\"lights\":["); manifest.append(s.lights); }
    manifest.append("],\"files\":[");
    for i in files.names.len {
        if i > 0 { manifest.push(','); }
        json::format_string(manifest,file_key(files,i));
    }
    manifest.append("]}\n");
    let path = str(dir,"/",s.prefix,".import.json");
    var previous: u8[>..] = [];
    let prior = read_file(path,previous);
    if !gl_store(path,manifest) { return false; }
    if prior {
        var doc: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let old,_ = parse_json(previous,doc,strings);
        let list = json::member(old,"files");
        if list && json_is_arr(list) {
            var item .= list.first;
            while item {
                let key,ok = json::as_string(item);
                let generated = ends_with(key,".mesh.json") || ends_with(key,".material.json") ||
                                  ends_with(key,".png") || ends_with(key,".jpg") || ends_with(key,".gtex");
                if ok && generated && safe_relative(key) && !contains(key,'/') && !contains(key,'\\') &&
                   (starts_with(key,str(s.prefix,"_")) || key == str(s.prefix,".mesh.json")) && !has_path(files,key) {
                    let _ = delete_file(str(dir,"/",key));
                }
                item .= item.next;
            }
        }
    }
    return true;
}

fn gl_image(root: json::Node&, buffers: const GlBuffers&, s: GlImport&, texture: json::Node&) -> i64 {
    let tex = gl_at(root,"textures",gl_int(texture,"index"));
    let index = gl_int(tex,"source");
    let image = gl_at(root,"images",index);
    if !image { return -1; }
    for f,i in s.files { if f.image == index { return i; } }
    var raw: u8[>..] = [];
    if !gl_image_bytes(root,image,buffers,s.directory,raw) { return -1; }
    let jpg = raw.len >= 2 && raw[0] == 255 && raw[1] == 216;
    if !jpg && !(raw.len >= 4 && raw[0] == 137 && raw[1..4] == "PNG") { return -2; }
    var label: u8[>..] = [];
    label.append(gl_text(image,"name"));
    if label.len == 0 { label.append("image"); format(label,index); }
    let file = gl_add(s,label,if jpg { ".jpg" } else { ".png" },raw);
    s.files[file].image = index;
    return file;
}

fn gl_uv_transform(info: json::Node&, transform: u8[>..]&) -> bool {
    let ext = json::member(json::member(info,"extensions"),"KHR_texture_transform");
    if !ext || transform.len != 0 { return true; }
    var offset: f32[2] = [0.0;2];
    var scale: f32[2] = [1.0;2];
    if !gl_array(ext,"offset",offset) || !gl_array(ext,"scale",scale) { return false; }
    if offset[0] != 0.0 || offset[1] != 0.0 { transform.append("\"offset\":"); gl_numbers(transform,offset); }
    if scale[0] != 1.0 || scale[1] != 1.0 {
        if transform.len > 0 { transform.push(','); }
        transform.append("\"scale\":"); gl_numbers(transform,scale);
    }
    let angle = gl_float(ext,"rotation");
    if angle != 0.0 {
        if transform.len > 0 { transform.push(','); }
        transform.append("\"rotation\":"); format(transform,angle);
    }
    return true;
}

fn gl_material(root: json::Node&, buffers: const GlBuffers&, s: GlImport&, index: i64) -> i64 {
    for f,i in s.files { if f.material == index { return i; } }
    let node = gl_at(root,"materials",index);
    if index < -1 || (index >= 0 && !node) { return -1; }
    var label: u8[>..] = [];
    label.append(gl_text(node,"name"));
    if label.len == 0 {
        if index < 0 { label.append("default"); }
        else { label.append("material"); format(label,index); }
    }
    let pbr = json::member(node,"pbrMetallicRoughness");
    let ext = json::member(node,"extensions");
    let mode = gl_text(node,"alphaMode");
    var color: f32[4] = [1.0;4];
    var emit: f32[3] = [0.0;3];
    if !gl_array(pbr,"baseColorFactor",color) || !gl_array(node,"emissiveFactor",emit) { return -1; }
    for &c in color { c = clamp_f32(c,0.0,1.0); }
    color[3] = if mode == "BLEND" { clamp_f32(color[3],1.0/255.0,1.0) } else { 1.0 };
    let strength = gl_float(json::member(ext,"KHR_materials_emissive_strength"),"emissiveStrength",1.0);
    let params: f32[4] = [
        1.0-clamp_f32(gl_float(pbr,"roughnessFactor",1.0) as! f32,0.0,1.0),
        clamp_f32(gl_float(pbr,"metallicFactor",1.0) as! f32,0.0,1.0),
        (max_f64(emit[0],max_f64(emit[1],emit[2]))*strength) as! f32,0.0,
    ];
    var out: u8[>..] = [];
    out.append("{\"shader\":"); json::format_string(out,s.shader);
    out.append(",\"color\":"); gl_numbers(out,color);
    out.append(",\"lighting\":");
    if json::member(ext,"KHR_materials_unlit") { out.append("\"unlit\""); } else { out.append("\"lit\""); }
    out.append(",\"instanceParameters\":"); gl_numbers(out,params);
    if mode == "MASK" { out.append(",\"alphaCutoff\":"); format(out,clamp_f64(gl_float(node,"alphaCutoff",0.5),0.0,1.0)); }
    if mode == "BLEND" { out.append(",\"blend\":true"); }
    var transform: u8[>..] = [];
    let slots: const u8[:][3] = ["baseColorTexture","normalTexture","emissiveTexture"];
    let keys: const u8[:][3] = ["texture","normalTexture","emissiveTexture"];
    for field,i in slots {
        if i == 2 {
            let mr = json::member(pbr,"metallicRoughnessTexture");
            if mr && !gl_uv_transform(mr,transform) { return -1; }
            let packed_id = gl_orm(root,buffers,s,json::member(node,"occlusionTexture"),mr,label);
            if packed_id == -1 { return -1; }
            if packed_id >= 0 { out.append(",\"ormTexture\":"); json::format_string(out,gl_key(s,packed_id)); }
        }
        let info = json::member(if i == 0 { pbr } else { node },field);
        if info {
            let id = gl_image(root,buffers,s,info);
            if id == -1 { return -1; }
            if id >= 0 {
                out.push(','); json::format_key(out,keys[i]); json::format_string(out,gl_key(s,id));
            }
            if !gl_uv_transform(info,transform) { return -1; }
        }
    }
    if transform.len > 0 { out.append(",\"uvTransform\":{"); out.append(transform); out.push('}'); }
    if !gl_surface(root,buffers,s,ext,out) { return -1; }
    out.append("}\n");
    let id = gl_add(s,label,".material.json",out);
    s.files[id].material = index;
    return id;
}

fn gl_image_bytes(root: json::Node&, image: json::Node&, buffers: const GlBuffers&, directory: const u8[:], raw: u8[>..]&) -> bool {
    if json::member(image,"uri") {
        if !gl_uri(gl_text(image,"uri"),directory,raw) { return false; }
    } else {
        let view,_ = gl_view(root,buffers,gl_int(image,"bufferView"));
        if view.len == 0 { return false; }
        raw.append(buffers.data[view.start..view.start+view.len]);
    }
    return true;
}

fn gl_texture_source(root: json::Node&, info: json::Node?) -> i64 {
    return gl_int(gl_at(root,"textures",gl_int(info,"index")),"source");
}

fn gl_orm_source(root: json::Node&, b: const GlBuffers&, s: const GlImport&, index: i64,
                 pixels: u8[>..]&) -> i64, i64, bool {
    if index < 0 { return 0,0,true; }
    let image = gl_at(root,"images",index);
    var raw: u8[>..] = [];
    if !image || !gl_image_bytes(root,image,b,s.directory,raw) { return 0,0,false; }
    return decode_image(raw,pixels);
}

// The shader samples all three linear channels with the same UVs.
fn gl_orm(root: json::Node&, b: const GlBuffers&, s: GlImport&, occ: json::Node?, mr: json::Node?,
          label: const u8[:]) -> i64 {
    if !occ && !mr { return -2; }
    let ai = gl_texture_source(root,occ);
    let mi = gl_texture_source(root,mr);
    if (occ && ai < 0) || (mr && mi < 0) { return -1; }
    if occ && ai == mi { return gl_image(root,b,s,occ); }
    var a: u8[>..] = [];
    var m: u8[>..] = [];
    let aw,ah,aok = gl_orm_source(root,b,s,ai,a);
    let mw,mh,mok = gl_orm_source(root,b,s,mi,m);
    let w = if aw > mw { aw } else { mw };
    let h = if ah > mh { ah } else { mh };
    if !aok || !mok || w <= 0 || h <= 0 || w > 67108864/h { return -1; }
    var pixels: u8[>..] = [];
    pixels.resize(w*h*4,255);
    for y in h {
        for x in w {
            let at = (y*w+x)*4;
            if aw > 0 { pixels[at] = a[(y*ah/h*aw+x*aw/w)*4]; }
            if mw > 0 {
                let src = (y*mh/h*mw+x*mw/w)*4;
                pixels[at+1] = m[src+1];
                pixels[at+2] = m[src+2];
            }
        }
    }
    var encoded: u8[>..] = [];
    if !png_encode_rgba(w,h,pixels,encoded) { return -1; }
    let id = gl_add(s,label,"_orm.png",encoded);
    s.files[id].image = gl_count(root,"images")+id;
    return id;
}

fn gl_surface(root: json::Node&, b: const GlBuffers&, s: GlImport&, ext: json::Node?, out: u8[>..]&) -> bool {
    if !ext { return true; }
    var data: u8[>..] = [];
    let groups: const u8[:][8] = ["KHR_materials_clearcoat","KHR_materials_sheen","KHR_materials_anisotropy",
        "KHR_materials_transmission","KHR_materials_volume","KHR_materials_ior","KHR_materials_specular",
        "KHR_materials_emissive_strength"];
    let owners: i64[14] = [0,0,1,1,2,2,3,4,4,4,5,6,6,7];
    let fields: const u8[:][14] = ["clearcoatFactor","clearcoatRoughnessFactor","sheenColorFactor",
        "sheenRoughnessFactor","anisotropyStrength","anisotropyRotation","transmissionFactor","thicknessFactor",
        "attenuationDistance","attenuationColor","ior","specularFactor","specularColorFactor","emissiveStrength"];
    let names: const u8[:][14] = ["clearcoat","clearcoatRoughness","sheenColor","sheenRoughness","anisotropy",
        "anisotropyRotation","transmission","thickness","attenuationDistance","attenuationColor","ior",
        "specular","specularColor","emissiveStrength"];
    for field,i in fields {
        let group = json::member(ext,groups[owners[i]]);
        if !json::member(group,field) { continue; }
        if data.len > 0 { data.push(','); }
        json::format_key(data,names[i]);
        let high = if (i <= 6 && i != 5) || i == 9 { 1.0 } else { 3.4028234e38 };
        if i == 2 || i == 9 || i == 12 {
            var rgb: f32[3] = [0.0;3];
            if !gl_array(group,field,rgb) { return false; }
            for &v in rgb { v = clamp_f32(v,0.0,high as! f32); }
            gl_numbers(data,rgb);
        } else {
            let low = if i == 4 { -1.0 } else if i == 5 { -high } else if i == 10 { 1.0 } else { 0.0 };
            format(data,clamp_f64(gl_float(group,field),low,high) as! f32);
        }
    }
    let texture_group: i64[10] = [0,0,0,1,1,2,3,4,6,6];
    let textures: const u8[:][10] = ["clearcoatTexture","clearcoatRoughnessTexture","clearcoatNormalTexture",
        "sheenColorTexture","sheenRoughnessTexture","anisotropyTexture","transmissionTexture","thicknessTexture",
        "specularTexture","specularColorTexture"];
    for field,i in textures {
        let info = json::member(json::member(ext,groups[texture_group[i]]),field);
        if !info { continue; }
        let id = gl_image(root,b,s,info);
        if id == -1 { return false; }
        if id < 0 { continue; }
        if data.len > 0 { data.push(','); }
        json::format_key(data,field); json::format_string(data,gl_key(s,id));
    }
    if data.len > 0 { out.append(",\"surface\":{"); out.append(data); out.push('}'); }
    return true;
}
