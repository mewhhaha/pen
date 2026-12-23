// Both import commands use one document traversal and asset writer.
import std;
import os;
import json;
import json_parse;
import assets;
import text_util;
import math_ext;
import gltf_data;
import gltf_assets;
import gltf_mesh;
import gltf_rig;
import gltf_scene;

fn gl_error(message: const u8[:]) -> i64 {
    write_stderr(str("glTF: ",message,"\n"));
    return 1;
}

fn gl_preset(s: const GlImport&, dir: const u8[:], source: const u8[:], name: const u8[:],
             custom_name: bool, path: const u8[:], scale: f32) -> bool {
    var scene: u8[>..] = [];
    if path.len == 0 { path_join(dir,str(name,".scene.json"),scene); } else { scene.append(path); }
    var start: i64 = 0;
    for c,i in scene { if c == '/' { start = i+1; } }
    var out: u8[>..] = [];
    out.append("{\"source\":"); json::format_string(out,source);
    out.append(",\"scene_file\":"); json::format_string(out,scene[start..]);
    out.append(",\"options\":{\"shader\":"); json::format_string(out,s.shader);
    if custom_name { out.append(",\"name\":"); json::format_string(out,name); }
    if path.len > 0 { out.append(",\"scene_path\":"); json::format_string(out,path); }
    out.append(",\"optimize_vertices\":false,\"root_scale\":"); format(out,scale);
    out.append("},\"node_count\":"); format(out,s.node_count);
    out.append(",\"lod_groups\":"); format(out,s.groups);
    out.append(",\"colliders\":"); format(out,s.colliders);
    out.append("}\n");
    if !ensure_directory(path_dir(scene)) || !gl_store(scene,s.scene) ||
       !gl_store(str(dir,"/",name,".import-scene.json"),out) { return false; }
    print("Imported scene '",name,"' (",s.node_count," nodes, ",s.meshes.len," meshes, ",
          s.groups," LOD groups, ",s.colliders," colliders) -> ",scene);
    return true;
}

fn gl_command(scene: bool) -> i64 {
    let argv = args();
    var s = GlImport {};
    var source: u8[>..] = [];
    var dir: u8[>..] = [];
    var name: u8[>..] = [];
    var path: u8[>..] = [];
    var scale: f32 = 1.0;
    var i: i64 = 2;
    while i < argv.len {
        let key = argv[i]; i += 1;
        if key == "--help" || key == "-h" {
            print("pen ",argv[1]," FILE [--out DIR] [--name NAME] [--shader KEY]");
            if scene { print("  --scene FILE   Scene manifest path\n  --scale N      Scale root nodes"); }
            else { print("  --vat FPS [--vat-shader KEY]   Bake skin animation textures"); }
            return 0;
        }
        if !starts_with(key,"-") && source.len == 0 { source.append(key); continue; }
        if i >= argv.len { return gl_error(str("unexpected argument ",key)); }
        let value = argv[i]; i += 1;
        if key == "--out" { dir.append(value); }
        else if key == "--name" { name.append(value); }
        else if key == "--shader" { s.shader.append(value); }
        else if !scene && key == "--vat-shader" { s.vat_shader.append(value); }
        else if !scene && key == "--vat" {
            let v,ok = parse_flt(value);
            s.vat_fps = v as! f32;
            if !ok || !is_finite_f32(s.vat_fps) || s.vat_fps <= 0.0 { return gl_error("expected positive VAT frame rate"); }
        }
        else if scene && key == "--scene" { path.append(value); }
        else if scene && key == "--scale" {
            let v,ok = parse_flt(value);
            scale = v as! f32;
            if !ok || !is_finite_f32(scale) { return gl_error("invalid root scale"); }
        } else { return gl_error(str("unexpected argument ",key)); }
    }
    if source.len == 0 { return gl_error("missing source file"); }
    if dir.len == 0 { dir.append("src/assets"); }
    let custom = name.len > 0;
    if !custom { name.append(path_stem(source)); }
    if !safe_relative(name) || contains(name,'/') { return gl_error("invalid asset name"); }
    gl_label(s.prefix,name);
    if s.shader.len == 0 { s.shader.append("scene.wgsl"); }
    if s.vat_shader.len == 0 { s.vat_shader.append("vat.wgsl"); }
    if !safe_relative(s.vat_shader) { return gl_error("invalid vertex animation shader key"); }
    if !safe_relative(s.shader) { return gl_error("expected a shader key in the assets directory"); }
    s.directory.append(path_dir(source));
    var raw: u8[>..] = [];
    if !read_file(source,raw) { return gl_error(str("cannot read ",source)); }
    let text,blob = gl_document(raw);
    if text.len == 0 { return gl_error("invalid GLB header or chunks"); }
    var doc: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root,err = parse_json(raw[text.start..text.start+text.len],doc,strings);
    if !root || !json_is_obj(root) || gl_text(json::member(root,"asset"),"version") != "2.0" {
        return gl_error(str("expected glTF 2.0 ",err));
    }
    let supported: const u8[:][12] = ["KHR_materials_unlit","KHR_materials_emissive_strength",
        "KHR_materials_clearcoat","KHR_materials_sheen","KHR_materials_anisotropy","KHR_materials_transmission",
        "KHR_materials_volume","KHR_materials_ior","KHR_materials_specular","KHR_texture_transform",
        "KHR_lights_punctual","EXT_mesh_gpu_instancing"];
    for i in gl_count(root,"extensionsRequired") {
        let key,valid = json::as_string(gl_at(root,"extensionsRequired",i));
        var found = false;
        for known in supported { if known == key { found = true; break; } }
        if !valid || !found { return gl_error(str("unsupported required extension ",key)); }
    }
    var b = GlBuffers {};
    if !gl_buffers(root,s.directory,raw[blob.start..blob.start+blob.len],b) { return gl_error("invalid or missing buffer"); }
    if !gl_walk(root,s,scale) { return gl_error("invalid scene hierarchy, repeated node or missing mesh"); }
    if !gl_animations(root,b,s) { return gl_error("invalid animation channels or keyframes"); }
    if !gl_meshes(root,b,s) { return gl_error("invalid geometry, material, texture or animation bake"); }
    if !gl_scene(root,s,source,name) { return gl_error("invalid scene metadata"); }
    if !gl_publish(s,source,dir) { return gl_error(str("cannot publish assets to ",dir)); }
    if scene {
        if !gl_preset(s,dir,source,name,custom,path,scale) { return gl_error("cannot write scene or preset"); }
    } else {
        for m in s.meshes { print(gl_key(s,m.mesh)," with ",gl_key(s,m.material)); }
        print(source,": ",s.meshes.len," meshes into ",dir);
    }
    return 0;
}
