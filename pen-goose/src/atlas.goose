// Pipeline sprite atlas. The map is independent of the language plugin.
// Each image keeps its source dimensions and offset after alpha trimming.
import std;
import os;
import json;
import json_parse;
import globs;
import pipeline_graph;
import text_util;
import assets;
import staging;
import png;
import texture;
import rectangles;
import deflate;

struct AtlasSettings {
    limit: i64 = 2048,
    extrude: i64 = 1,
    spacing: i64 = 1,
    tight: bool = true,
    trim: bool = true,
}

struct AtlasSource {
    start: i64,
    width: i64,
    height: i64,
    visible: PixelRect,
}

fn atlas_settings(raw: const u8[:], config: AtlasSettings&, stem: u8[>..]&, module: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(raw,nodes,decoded);
    if !root || !json_is_obj(root) { return false; }
    var opt .= root.first;
    while opt {
        let k = opt.key;
        if k == "out" || k == "squid" {
            let path,ok = json::as_string(opt);
            if !ok || !safe_relative(path) { return false; }
            if k == "out" { stem.append(path); } else { module.append(path); }
        } else if k == "powerOfTwo" || k == "trim" {
            let v,ok = json::as_bool(opt);
            if !ok { return false; }
            if k == "trim" { config.trim = v; } else { config.tight = !v; }
        } else {
            let v,ok = json::as_i64(opt);
            if !ok || v < 0 || v > 16384 { return false; }
            if k == "maxSize" { config.limit = v; }
            else if k == "extrude" { config.extrude = v; }
            else if k == "spacing" { config.spacing = v; }
            else { return false; }
        }
        opt .= opt.next;
    }
    return config.limit > 0 && stem.len > 0;
}

fn atlas_basename(path: const u8[:]) -> const u8[:] {
    var n = path.len;
    while n > 0 && path[n-1] != '/' { n -= 1; }
    return path[n..];
}

fn sprite_name(path: const u8[:]) -> u8[>..] {
    var text: u8[>..] = [];
    for c in atlas_basename(path) {
        if c == '.' { break; }
        if (c & 192) == 128 { continue; }
        if c >= '0' && c <= '9' {
            if text.len == 0 { text.push('_'); }
            text.push(c);
        } else if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') { text.push(c); }
        else { text.push('_'); }
    }
    if text.len == 0 { text.push('_'); }
    return text;
}

fn alpha_bounds(pixels: const u8[:], width: i64, height: i64) -> PixelRect {
    var left = width;
    var right: i64 = 0;
    var top = height;
    var bottom: i64 = 0;
    for y in height {
        for x in width {
            if pixels[(y*width+x)*4+3] != 0 {
                left = min(left,x);
                right = max(right,x+1);
                top = min(top,y);
                bottom = y+1;
            }
        }
    }
    if right == 0 { return PixelRect {0,0,1,1}; }
    return PixelRect {left,top,right-left,bottom-top};
}

fn read_sprites(c: AtlasSettings, root: const u8[:], paths: const PathSet&, names: PathSet&,
                images: AtlasSource[>..]&, sizes: PixelRect[>..]&, pixels: u8[>..]&) -> bool {
    let extra = c.extrude*2+c.spacing;
    if paths.names.len == 0 { return pipeline_error("atlas sources name no images"); }
    for _,i in paths.names {
        let path = file_key(paths,i);
        let name = sprite_name(path);
        if has_path(names,name) { return pipeline_error(str("two sprites would both be called ",name)); }
        add_path(names,name);
        var data: u8[>..] = [];
        var rgba: u8[>..] = [];
        if !read_file(str(root,"/",path),data) { return pipeline_error(str("cannot read ",path)); }
        let w,h,ok = decode_image(data,rgba);
        if !ok { return pipeline_error(str("cannot decode ",path)); }
        var visible = PixelRect {0,0,w,h};
        if c.trim { visible = alpha_bounds(rgba,w,h); }
        images.push(AtlasSource {pixels.len,w,h,visible});
        sizes.push(PixelRect {0,0,visible.w+extra,visible.h+extra});
        pixels.append(rgba);
    }
    return true;
}

fn paint_cell(pixels: const u8[:], image: AtlasSource, cell: PixelRect, border: i64,
              page_width: i64, dest: u8[:]) {
    let v = image.visible;
    for y in v.h+2*border {
        let sy = v.y+min(v.h-1,max(0,y-border));
        for x in v.w+2*border {
            let sx = v.x+min(v.w-1,max(0,x-border));
            let src = image.start+(sy*image.width+sx)*4;
            let at = ((cell.y+y)*page_width+cell.x+x)*4;
            for k in 4 { dest[at+k] = pixels[src+k]; }
        }
    }
}

fn atlas_png(w: i64, h: i64, rgba: const u8[:], out: u8[>..]&) {
    let signature: u8[8] = [137,80,78,71,13,10,26,10];
    out.append(signature);
    var header: u8[>..] = [];
    png_put_be32(header,w as! u32);
    png_put_be32(header,h as! u32);
    let kind: u8[5] = [8,6,0,0,0];
    header.append(kind);
    png_write_chunk(out,"IHDR",header);
    var lines: u8[>..] = [];
    for y in h {
        lines.push(0);
        lines.append(rgba[y*w*4..(y+1)*w*4]);
    }
    var compressed: u8[>..] = [];
    zlib_deflate(lines,compressed);
    png_write_chunk(out,"IDAT",compressed);
    png_write_chunk(out,"IEND","");
}

fn atlas_header(text: u8[>..]&, step: const u8[:], stem: const u8[:]) {
    format(text,"// Generated by pen's atlas step (",step," in pipeline.json); do not edit.\n");
    format(text,"// Each sprite's place in its page of ",stem,".png (page 1 is ",stem,"_1.png,\n");
    text.append("// and so on): texture coordinates for ink's `ui.image`, and its size in\n");
    text.append("// pixels, trimmed, with where its pixels were in the whole image.\n\n");
    text.append("type Frame is data = $Frame { page: U32, u0: F32, v0: F32, u1: F32, v1: F32, width: F32, height: F32, left: F32, top: F32, full_width: F32, full_height: F32 }\n\n");
}

fn atlas_frame(out: u8[>..]&, module: u8[>..]&, name: const u8[:], source: const u8[:],
               image: AtlasSource, cell: PageCell, page: PixelRect, border: i64) {
    let x = cell.rect.x+border;
    let y = cell.rect.y+border;
    let r = image.visible;
    let uv: f64[4] = [x as f64/page.w,y as f64/page.h,(x+r.w) as f64/page.w,(y+r.h) as f64/page.h];
    let axes: const u8[:][4] = ["u0","v0","u1","v1"];
    out.append("\n    {\n      \"name\": ");
    json::format_string(out,name);
    out.append(",\n      \"source\": ");
    json::format_string(out,source);
    format(out,",\n      \"page\": ",cell.page,",\n      \"x\": ",x,",\n      \"y\": ",y);
    format(out,",\n      \"width\": ",r.w,",\n      \"height\": ",r.h);
    for value,k in uv {
        format(out,",\n      \"",axes[k],"\": ");
        json::format_number(out,value);
    }
    format(out,",\n      \"trimX\": ",r.x,",\n      \"trimY\": ",r.y);
    format(out,",\n      \"sourceWidth\": ",image.width,",\n      \"sourceHeight\": ",image.height,"\n    }");
    if module.len == 0 { return; }
    format(module,"const ",name," = $Frame { page: ",cell.page);
    for value,k in uv {
        format(module,", ",axes[k],": ");
        // Exact half-millionths in binary are odd multiples of 1/128.
        // Match ties-to-even when the lower decimal digit is even.
        let n = (value*128.0) as! i64;
        if n%4 == 1 && n as f64 == value*128.0 { format_flt(module,value-1e-12,6); }
        else { format_flt(module,value,6); }
    }
    format(module,", width: ",r.w,".000000, height: ",r.h,".000000, left: ",r.x,".000000, top: ",r.y);
    format(module,".000000, full_width: ",image.width,".000000, full_height: ",image.height,".000000 }\n");
}

fn write_atlas(root: const u8[:], key: const u8[:], data: const u8[:]) -> bool {
    let path = str(root,"/",key);
    let parent = path_dir(path);
    var actual: u8[>..] = [];
    if !destination_path(parent,actual) || actual[..] != parent ||
       !ensure_directory(parent) || !write_file_atomic(path,data) {
        return pipeline_error(str("cannot write ",path));
    }
    return true;
}

fn build_atlas(g: const AssetPipeline&, step: AssetStep, root: const u8[:]) -> bool {
    var config = AtlasSettings {};
    var stem: u8[>..] = [];
    var squid: u8[>..] = [];
    if !atlas_settings(step_string(g,step.options),config,stem,squid) { return pipeline_error("invalid atlas options"); }
    let map_file = str(stem,".atlas.json");
    if !step_matches(g,step.outputs,map_file) || !step_matches(g,step.outputs,str(stem,".png")) ||
       (squid.len > 0 && !step_matches(g,step.outputs,squid)) {
        return pipeline_error("the atlas outputs must name all its files");
    }
    var paths = PathSet {};
    step_files(g,root,step.sources,paths);
    var names = PathSet {};
    var images: AtlasSource[>..] = [];
    var sizes: PixelRect[>..] = [];
    var pixels: u8[>..] = [];
    if !read_sprites(config,root,paths,names,images,sizes,pixels) { return false; }
    var cells: PageCell[>..] = [];
    var pages: PixelRect[>..] = [];
    if !pack_rects(sizes,config.limit,config.tight,pages,cells) {
        return pipeline_error(str("sprite does not fit in a page of ",config.limit," a side"));
    }
    var map_text = str("{\n  \"pages\": [");
    var module: u8[>..] = [];
    if squid.len > 0 { atlas_header(module,step_string(g,step.name),stem); }
    var area: i64 = 0;
    var used: i64 = 0;
    var report = str("atlas: ",cells.len," sprites in ",pages.len,if pages.len == 1 { " page (" } else { " pages (" });
    for page,i in pages {
        var file = str(stem);
        if i > 0 { format(file,"_",i); }
        file.append(".png");
        var rgba: u8[>..] = [];
        rgba.resize(page.w*page.h*4,0);
        area += page.w*page.h;
        for cell,j in cells {
            if cell.page == i { paint_cell(pixels,images[j],cell.rect,config.extrude,page.w,rgba); }
        }
        var encoded: u8[>..] = [];
        atlas_png(page.w,page.h,rgba,encoded);
        if !write_atlas(root,file,encoded) { return false; }
        if i > 0 { map_text.push(','); report.append(", "); }
        format(report,page.w," x ",page.h);
        map_text.append("\n    {\n      \"image\": ");
        json::format_string(map_text,atlas_basename(file));
        format(map_text,",\n      \"width\": ",page.w,",\n      \"height\": ",page.h,"\n    }");
    }
    map_text.append("\n  ],\n  \"sprites\": [");
    for image,i in images {
        if i > 0 { map_text.push(','); }
        used += image.visible.w*image.visible.h;
        atlas_frame(map_text,module,file_key(names,i),file_key(paths,i),image,cells[i],pages[cells[i].page],config.extrude);
    }
    map_text.append("\n  ]\n}");
    if !write_atlas(root,map_file,map_text) || (squid.len > 0 && !write_atlas(root,squid,module)) { return false; }
    let rate = used*100/area;
    let rem = (used*100%area)*2;
    let up = rem > area || (rem == area && rate%2 != 0);
    write_stderr(str(report,"), ",if up { rate+1 } else { rate },"% of it theirs\n"));
    return true;
}
