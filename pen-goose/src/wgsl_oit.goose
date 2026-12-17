// Turn a mesh color entry into a weighted transparency entry. Work from
// tokens so comments, attributes and generic types cannot split a parameter.
import std;
import wgsl_tokens;

fn position_builtin(code: const u8[:], t: const ShaderToken[:], i: i64) -> bool {
    return shader_token(code,t,i) == "@" && shader_token(code,t,i+1) == "builtin" &&
           shader_token(code,t,i+2) == "(" && shader_token(code,t,i+3) == "position" &&
           shader_token(code,t,i+4) == ")";
}

fn oit_position_field(code: const u8[:], t: const ShaderToken[:], name: const u8[:]) -> const u8[:] {
    for i in t.len {
        if shader_token(code,t,i) != "struct" || shader_token(code,t,i+1) != name ||
           shader_token(code,t,i+2) != "{" { continue; }
        let end = t[i+2].close;
        for j in i+3..end {
            if position_builtin(code,t,j) {
                let field = after_attributes(code,t,j);
                if shader_token(code,t,field+1) == ":" { return shader_token(code,t,field); }
            }
        }
        break;
    }
    return "";
}

fn oit_parameters(code: const u8[:], t: const ShaderToken[:], start: i64, end: i64,
                  declaration: u8[>..]&, params: u8[>..]&, call: u8[>..]&, position: u8[>..]&) -> bool {
    var i = start;
    while i < end {
        let name_at = after_attributes(code,t,i);
        let name = shader_token(code,t,name_at);
        if !shader_name(name) || shader_token(code,t,name_at+1) != ":" { return false; }
        let stop = after_type(code,t,name_at+2);
        if stop < 0 || stop > end || (stop < end && shader_token(code,t,stop) != ",") { return false; }
        if params.len > 0 { declaration.append(", "); params.append(", "); call.append(", "); }
        declaration.append(code[t[i].start..t[stop-1].end]);
        params.append(code[t[name_at].start..t[stop-1].end]);
        call.append(name);
        if position.len == 0 {
            for j in i..name_at {
                if position_builtin(code,t,j) { position.append(name); position.append(".w"); break; }
            }
            if position.len == 0 {
                let field = oit_position_field(code,t,shader_token(code,t,name_at+2));
                if field.len > 0 {
                    position.append(name);
                    position.push('.');
                    position.append(field);
                    position.append(".w");
                }
            }
        }
        i = stop+1;
    }
    if position.len == 0 {
        if declaration.len != 0 { declaration.append(", "); }
        declaration.append("@builtin(position) _pen_oit_pos: vec4f");
        position.append("_pen_oit_pos.w");
    }
    return true;
}

fn derive_oit(code: const u8[:], clip_w: bool, out: u8[>..]&) -> bool {
    var t: ShaderToken[>..] = [];
    if !tokenize_shader(code,t) { return false; }
    var frag: i64 = -1;
    for i in t.len {
        if shader_token(code,t,i) != "@" || shader_token(code,t,i+1) != "fragment" ||
           shader_token(code,t,i+2) != "fn" { continue; }
        let name = shader_token(code,t,i+3);
        if name == "fragment_oit" { return true; }
        if name == "fragment" && shader_token(code,t,i+4) == "(" { frag = i; }
    }
    if frag < 0 { return false; }
    let close = t[frag+4].close;
    if shader_token(code,t,close+1) != "->" || shader_token(code,t,close+2) != "@" ||
       shader_token(code,t,close+3) != "location" || shader_token(code,t,close+4) != "(" ||
       shader_token(code,t,close+5) != "0" || shader_token(code,t,close+6) != ")" { return false; }
    var body = close+8;
    if shader_token(code,t,body-1) == "vec4" && shader_token(code,t,body) == "<" &&
       shader_token(code,t,body+1) == "f32" && shader_token(code,t,body+2) == ">" { body += 3; }
    else if shader_token(code,t,body-1) != "vec4f" { return false; }
    if shader_token(code,t,body) != "{" { return false; }

    var declaration: u8[>..] = [];
    var params: u8[>..] = [];
    var call: u8[>..] = [];
    var position: u8[>..] = [];
    if !oit_parameters(code,t,frag+5,close,declaration,params,call,position) { return false; }
    out.append(code[..t[frag].start]);
    out.append("fn _pen_oit_inner(");
    out.append(params);
    out.append(") -> vec4f ");
    out.append(code[t[body].start..]);
    out.push('\n');
    out.append(embed_file("../out/oit-helpers.wgsl"));
    out.append("\n@fragment fn fragment_oit(");
    out.append(declaration);
    out.append(") -> OitOutput {\n  let _pen_oit_c = _pen_oit_inner(");
    out.append(call);
    // Naga 30 exposes SV_Position.w directly on D3D12. Other
    // backends supply WGSL's reciprocal of the clip-space w.
    out.append(");\n  let _pen_oit_z = clamp(");
    if !clip_w { out.append("1.0 / max("); }
    out.append(position);
    if !clip_w { out.append(", 5e-3)"); }
    out.append(", 0.1, 200.0);\n  return oit_pack(_pen_oit_c.rgb, _pen_oit_c.a, _pen_oit_z);\n}\n");
    return true;
}
