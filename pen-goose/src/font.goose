// pen font. Pack the cells tallest-first and retain the user's character
// order in the metrics. The atlas stores linear MTSDF data in a single mip.
import std;
import os;
import math;
import json;
import math_ext;
import truetype;
import cff;
import charstring;
import font_tables;
import font_variation;
import msdf_geometry;
import msdf_field;
import msdf_correction;
import texture;
import texture_encode;
import texture_formats;
import atlas;
import protocol;

struct FontOptions {
    em: f32 = 48.0, range: f32 = 4.0, width: i64 = 512,
    weighted: bool = false, weight: f32 = 0.0,
}

struct FontCell {
    code: i64, advance: f32,
    start: i64, end: i64, first: i64, limit: i64,
    left: i64 = 0, top: i64 = 0, w: i64 = 0, h: i64 = 0,
    x: i64 = 0, y: i64 = 0,
}

fn font_error(message: const u8[:]) -> i64 {
    write_stderr(str("font: ",message,"\n"));
    return 1;
}

fn font_pack(cells: FontCell[:],width: i64) -> i64 {
    var order: i64[>..] = [];
    for &cell,i in cells {
        if cell.w == 0 { continue; }
        var j = order.len;
        order.push(i);
        while j > 0 && cells[order[j-1]].h < cell.h {
            order[j] = order[j-1]; j -= 1;
        }
        order[j] = i;
    }
    var x: i64 = 0; var y: i64 = 0; var shelf: i64 = 0;
    for i in order {
        if x+cells[i].w > width { x = 0; y += shelf; shelf = 0; }
        cells[i].x = x; cells[i].y = y;
        x += cells[i].w;
        shelf = max(shelf,cells[i].h);
    }
    var h: i64 = 1;
    while h < y+shelf { h *= 2; }
    return h;
}

fn font_render(edges: MsEdge[:],ends: const i64[:],cell: FontCell,opts: FontOptions,pixels: u8[:]) {
    var shape = MsShape {};
    ms_prepare(edges,ends,mp(cell.left as f64,cell.top as f64),shape);
    var field: MsPixel[>..] = [];
    ms_field(shape,cell.w,cell.h,field);
    ms_correct(shape,field,cell.w,cell.h);
    let scale = 1.0/(2.0*(opts.range as f64));
    for &p,i in field {
        let dst = 4*((cell.y+i/cell.w)*opts.width+cell.x+i%cell.w);
        for d,k in p.v {
            pixels[dst+k] = floor(clamp_f64(0.5+d*scale,0.0,1.0)*255.0+0.5) as! u8;
        }
    }
}

fn font_ratio(a: i64,b: f32) -> f64 { return ((a as f32)/b) as f64; }

fn font_json(name: const u8[:],opts: FontOptions,height: i64,ascent: f64,descent: f64,
             cells: const FontCell[:],out: u8[>..]&) {
    let w = opts.width as f32;
    let h = height as f32;
    out.append("{\n  \"atlas\": ");
    json::format_string(out,atlas_basename(name));
    out.append(str(",\n  \"width\": ",opts.width,",\n  \"height\": ",height,
                   ",\n  \"em\": ",opts.em as f64,",\n  \"range\": ",opts.range as f64,
                   ",\n  \"spread\": ",(opts.range/opts.em) as f64,
                   ",\n  \"ascent\": ",ascent,",\n  \"descent\": ",descent,",\n  \"glyphs\": ["));
    for c,i in cells {
        if i != 0 { out.push(','); }
        out.append(str("\n    {\"code\": ",c.code,", \"u0\": ",font_ratio(c.x,w),", \"v0\": ",font_ratio(c.y,h),
                       ", \"u1\": ",font_ratio(c.x+c.w,w),", \"v1\": ",font_ratio(c.y+c.h,h)));
        out.append(str(", \"left\": ",font_ratio(c.left,opts.em),", \"top\": ",font_ratio(c.top,opts.em),
                       ", \"width\": ",font_ratio(c.w,opts.em),", \"height\": ",font_ratio(c.h,opts.em),
                       ", \"advance\": ",c.advance as f64,"}"));
    }
    out.append("\n  ]\n}\n");
}

fn font_bake(data: const u8[:],name: const u8[:],opts: FontOptions,chars: const f32[:]) -> i64 {
    if !ktx_base(name) { return font_error("expected a .ktx2 key without a format family"); }
    let head = tt_table(data,"head"); let hhea = tt_table(data,"hhea");
    let os2 = tt_table(data,"OS/2");
    let units = tt_u(head,18) as f32;
    let map = tt_charmap(data);
    let compact = tt_table(data,"loca").len == 0;
    let cff2 = tt_table(data,"CFF2");
    let program = if cff2.len > 0 { cff2 } else { tt_table(data,"CFF ") };
    var face = CffFace {};
    if head.len < 54 || units <= 0.0 || hhea.len < 36 || tt_u(hhea,34) == 0 ||
       (compact && !cff_face(program,face)) || tt_table(data,"hmtx").len == 0 || map.len == 0 {
        return font_error("expected an OpenType font with Unicode outlines and metrics");
    }
    var loc = TtLocation {};
    if opts.weighted {
        loc = tt_weight(data,opts.weight);
        if loc.axis < 0 { return font_error("font has no 'wght' axis"); }
    }
    let hvar = tt_table(data,"HVAR");
    let mvar = tt_table(data,"MVAR");
    var ascent = tt_i(hhea,4); var descent = tt_i(hhea,6);
    if os2.len >= 78 {
        let typo = (tt_u(os2,62)&128) != 0;
        if typo || (ascent == 0 && descent == 0) {
            ascent = tt_i(os2,68); descent = tt_i(os2,70);
            if !typo && ascent == 0 && descent == 0 {
                ascent = tt_u(os2,74); descent = -tt_u(os2,76);
            }
        }
    }
    ascent += tt_mvar(mvar,"hasc",loc);
    descent += tt_mvar(mvar,"hdsc",loc);
    let scale = (opts.em as f64)/(units as f64);
    let margin = (ceil(opts.range as f64) as! i64)+1;
    let then = clock_ns();
    var edges: MsEdge[>..] = [];
    var ends: i64[>..] = [];
    var cells: FontCell[>..] = [];
    for codepoint in chars {
        let code = codepoint as i64;
        var seen = false;
        for &c in cells { if c.code == code { seen = true; break; } }
        if seen { continue; }
        let id = tt_lookup(map,code);
        if id == 0 { continue; }
        let start = edges.len; let first = ends.len;
        let base,_ = tt_advance(data,id);
        var advance = base;
        if compact {
            if !cff_outline(program,face,id,scale,tt_u(head,18),loc,edges,ends) {
                return font_error(str("invalid CFF glyph ",code));
            }
        } else {
            var outline = TtOutline {};
            if !tt_read(data,id,0,loc,outline) { return font_error(str("invalid glyph ",code)); }
            var from: i64 = 0;
            for end in outline.ends {
                let at = edges.len;
                tt_contour(outline.points[from..end],scale,outline.origin,edges);
                if edges.len != at { ends.push(edges.len-start); }
                from = end;
            }
            advance = outline.advance;
        }
        // HVAR replaces gvar phantom-point advances, without moving the ink.
        if hvar.len >= 20 { advance = base+tt_hvar(hvar,id,loc); }
        var cell = FontCell {code:code,advance:(advance as! f32)/units,
                             start:start,end:edges.len,first:first,limit:ends.len};
        if edges.len > start {
            var lo = mp(MS_FAR,MS_FAR); var hi = mp(-MS_FAR,-MS_FAR);
            for &e in edges[start..] { ms_bounds(e,lo,hi); }
            if abs(lo.x) > 1.0e12 || abs(lo.y) > 1.0e12 || abs(hi.x) > 1.0e12 || abs(hi.y) > 1.0e12 {
                return font_error("invalid glyph bounds");
            }
            cell.left = (floor(lo.x) as! i64)-margin;
            cell.top = (floor(lo.y) as! i64)-margin;
            cell.w = (ceil(hi.x) as! i64)+margin-cell.left;
            cell.h = (ceil(hi.y) as! i64)+margin-cell.top;
            if cell.w > opts.width { return font_error(str("glyph ",code," is ",cell.w," pixels wide, wider than the atlas's ",opts.width)); }
            if cell.h > 16384 || cell.w*cell.h > 1048576 { return font_error("glyph cell is too large"); }
        }
        cells.push(cell);
    }
    let height = font_pack(cells,opts.width);
    if height*opts.width > 8388608 { return font_error("atlas exceeds 8 million pixels"); }
    var pixels: u8[>..] = [];
    pixels.resize(height*opts.width*4,0);
    for c in cells {
        if c.w != 0 { font_render(edges[c.start..c.end],ends[c.first..c.limit],c,opts,pixels); }
    }
    let tex = TextureInfo {width:opts.width,height:height,srgb:false,levels:1};
    var out: u8[>..] = [];
    var metrics: u8[>..] = [];
    ktx_file(tex,pixels,0,37,out);
    font_json(name,opts,height,font_ratio(ascent,units),font_ratio(-descent,units),cells,metrics);
    let base = name[..name.len-5];
    let path = str(base,".json");
    if !write_file_atomic(name,out) || !write_file_atomic(path,metrics) { return font_error("cannot write atlas and metrics"); }
    for suffix in KTX_SUFFIX {
        let stale = str(base,suffix);
        if is_dir(stale) || (file_exists(stale) && !delete_file(stale)) { return font_error(str("cannot remove ",stale)); }
    }
    var seconds: u8[>..] = [];
    format_flt(seconds,((clock_ns()-then) as f64)/1000000000.0,2);
    print("font: ",cells.len," glyphs in ",opts.width," x ",height,", ",name," and ",path,", in ",seconds," s");
    return 0;
}

fn font_command() -> i64 {
    let argv = args();
    var opts = FontOptions {};
    var source: u8[>..] = [];
    var name: u8[>..] = [];
    var chars: f32[>..] = [];
    var custom = false;
    var i: i64 = 2;
    while i < argv.len {
        let key = argv[i]; i += 1;
        if key == "--help" || key == "-h" {
            print("pen font FONT [--out FILE.ktx2] [--em 48] [--width 512] [--range 4] [--weight N] [--chars TEXT]");
            return 0;
        }
        if !starts_with(key,"-") && source.len == 0 { source.append(key); continue; }
        if i >= argv.len { return font_error(str("missing argument for ",key)); }
        let value = argv[i]; i += 1;
        if key == "--out" && name.len == 0 { name.append(value); }
        else if key == "--chars" && !custom { custom = true; utf8_to_codepoints(value,chars); }
        else if key == "--width" {
            let n,ok = parse_int(value);
            if !ok || n <= 0 || n > 16384 { return font_error("width must be 1..16384"); }
            opts.width = n;
        } else if key == "--em" || key == "--range" || key == "--weight" {
            let n,ok = parse_flt(value);
            if !ok || !is_finite_f64(n) || abs(n) > 65536.0 { return font_error(str("invalid ",key)); }
            if key == "--weight" { opts.weighted = true; opts.weight = n as! f32; }
            else if key == "--em" { opts.em = n as! f32; }
            else { opts.range = n as! f32; }
        } else { return font_error(str("unexpected argument ",key)); }
    }
    if opts.em <= 0.0 || opts.range <= 0.0 || !is_finite_f32(opts.range/opts.em) {
        return font_error("glyph size and range must be positive and finite");
    }
    if source.len == 0 { return font_error("missing font file"); }
    if !custom { for j in 95 { chars.push((32+j) as f32); } }
    if name.len == 0 {
        let file = atlas_basename(source);
        var end = source.len;
        for c,j in file { if c == '.' && j > 0 { end = source.len-file.len+j; } }
        name.append(source[..end]); name.append(".ktx2");
    }
    var data: u8[>..] = [];
    if !read_file(source,data) { return font_error(str("cannot read ",source)); }
    return font_bake(data,name,opts,chars);
}
