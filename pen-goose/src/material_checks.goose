// Validate the authored material before following its references. The
// runtime's defaults are useful for missing optional properties, but a check
// should report a malformed value instead of silently substituting one.
import json;
import std;
import math_ext;
import text_util;

const MATERIAL_F32: f64 = 3.4028234663852886e38;

fn material_missing(n: json::Node?) -> bool {
    if !n { return true; }
    match n.val { Null => { return true; }, _ => { return false; }, }
    return false;
}

fn material_number(n: json::Node?, low: f64, high: f64) -> bool {
    let v,ok = json::as_f64(n);
    return ok && is_finite_f64(v) && v >= low && v <= high;
}

fn material_vector(n: json::Node?, count: i64, low: f64, high: f64) -> bool {
    if !n || !json_is_arr(n) { return false; }
    var item .= n.first;
    var found: i64 = 0;
    while item {
        if !material_number(item,low,high) { return false; }
        found += 1;
        item .= item.next;
    }
    return found == count;
}

fn material_key(n: json::Node?) -> bool {
    let name,ok = json::as_string(n);
    return ok && name.len > 0;
}

fn material_uv(n: json::Node?) -> bool {
    if !n || material_missing(n) { return true; }
    if !json_is_obj(n) { return false; }
    var field .= n.first;
    while field {
        if field.key == "scale" || field.key == "offset" {
            if !material_missing(field) && !material_vector(field,2,-1.7976931348623157e308,1.7976931348623157e308) { return false; }
        } else if field.key == "rotation" {
            if !material_missing(field) && !material_number(field,-1.7976931348623157e308,1.7976931348623157e308) { return false; }
        } else { return false; }
        field .= field.next;
    }
    return true;
}

fn surface_field(n: json::Node?) -> bool {
    if !n { return false; }
    let key = n.key;
    if ends_with(key,"Texture") {
        let maps: const u8[:][13] = ["clearcoatTexture","clearcoatRoughnessTexture","clearcoatNormalTexture",
            "sheenColorTexture","sheenRoughnessTexture","anisotropyTexture","transmissionTexture","thicknessTexture",
            "specularTexture","specularColorTexture","iridescenceTexture","lightmapTexture","lightmapDirTexture"];
        for name in maps { if name == key { return material_missing(n) || material_key(n); } }
        return false;
    }
    if key == "sheenColor" || key == "attenuationColor" { return material_vector(n,3,0.0,1.0); }
    if key == "specularColor" { return material_vector(n,3,0.0,MATERIAL_F32); }
    if key == "clearcoat" || key == "clearcoatRoughness" || key == "sheenRoughness" ||
       key == "transmission" || key == "iridescence" { return material_number(n,0.0,1.0); }
    if key == "anisotropy" { return material_number(n,-1.0,1.0); }
    if key == "anisotropyRotation" { return material_number(n,-MATERIAL_F32,MATERIAL_F32); }
    if key == "ior" || key == "iridescenceIor" { return material_number(n,1.0,MATERIAL_F32); }
    if key == "thickness" || key == "attenuationDistance" || key == "specular" || key == "emissiveStrength" ||
       key == "iridescenceThicknessMin" || key == "iridescenceThicknessMax" || key == "dispersion" {
        return material_number(n,0.0,MATERIAL_F32);
    }
    return false;
}

fn inspect_material(obj: json::Node?, error: u8[>..]&) -> bool {
    if !obj || !json_is_obj(obj) { error.append("asset JSON must be an object"); return false; }
    if !material_key(json::member(obj,"shader")) { error.append("material shader must be an asset key"); return false; }
    let maps: const u8[:][6] = ["texture","normalTexture","layerTexture","ormTexture","emissiveTexture","fieldSource"];
    for field in maps {
        let item = json::member(obj,field);
        if material_missing(item) { continue; }
        let name,ok = json::as_string(item);
        if !ok || name.len == 0 { error.append(str("material ",field," must be an asset key")); return false; }
        if field == "fieldSource" && !safe_relative(name) { error.append(str("asset key must stay inside assets: ",name)); return false; }
    }
    if !material_uv(json::member(obj,"uvTransform")) { error.append("invalid material uvTransform"); return false; }
    let bounce = json::member(obj,"bounceColor");
    if !material_missing(bounce) && !material_vector(bounce,3,0.0,10.0) {
        error.append("material bounceColor must be three 0..10 channels"); return false;
    }
    let params = json::member(obj,"instanceParameters");
    if !material_missing(params) && !material_vector(params,4,-MATERIAL_F32,MATERIAL_F32) {
        error.append("material instanceParameters must be four finite float32 values"); return false;
    }
    let encoding = json::member(obj,"atlasEncoding");
    if encoding {
        let name,ok = json::as_string(encoding);
        if !ok || (name != "rgba" && name != "indexed-oct") {
            error.append("material atlasEncoding must be rgba or indexed-oct"); return false;
        }
        if name == "indexed-oct" {
            for field in maps[..3] {
                if material_missing(json::member(obj,field)) {
                    error.append("indexed-oct material requires index, normal, and palette textures"); return false;
                }
            }
        }
    }
    let color = json::member(obj,"color");
    if !color || !material_vector(color,4,0.0,1.0) {
        error.append("material color must be four 0..1 channels with a nonzero alpha"); return false;
    }
    var last .= color.first;
    while last && last.next { last .= last.next; }
    let alpha,_ = json::as_f64(last);
    if alpha == 0.0 { error.append("material color alpha must be nonzero"); return false; }
    let lighting,ok = json::as_string(json::member(obj,"lighting"));
    if !ok || (lighting != "lit" && lighting != "unlit") { error.append("material lighting must be lit or unlit"); return false; }
    let flags: const u8[:][8] = ["overlay","blend","aberration","scene_filter","decals","subsurface","shadow","raytrace"];
    for name in flags {
        let item = json::member(obj,name);
        if item {
            let _,valid = json::as_bool(item);
            if !valid { error.append(str("material ",name," must be a boolean")); return false; }
        }
    }
    let cutoff = json::member(obj,"alphaCutoff");
    if cutoff && !material_number(cutoff,0.0,1.0) { error.append("material alphaCutoff must be a finite 0..1 number"); return false; }
    let surface = json::member(obj,"surface");
    if surface && !material_missing(surface) {
        if !json_is_obj(surface) { error.append("material surface must be an object"); return false; }
        var field .= surface.first;
        while field {
            if !surface_field(field) { error.append(str("invalid material surface ",field.key)); return false; }
            field .= field.next;
        }
    }
    return true;
}
