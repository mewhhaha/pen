// Run only on a rejected render packet. The schema describes fixed fields,
// section sizes and relative limits. Resolve child records and trailing data
// at their owning path, even when the offending lane itself is missing.
import std;
import tunables;
import protocol;
import math_ext;
import packets;
import packet_origin;

const BAD_FRAME: const u8[:] = "game returned a truncated, oversized or nonfinite frame";
const BAD_COUNT: const u8[:] = "game returned an invalid frame count or flag";
const BAD_HEADER: const u8[:] = "game returned an invalid frame header or state schema";

root struct FrameIssue {
    path: u8[>..] = [],
    message: u8[>..] = [],
    cause: u8[>..] = [],
    lane: i64 = -1,
    extras: i64 = 0,
    children: i64 = 0,
    children_end: i64 = 0,
}

// Large integral f32 values may round-trip with fewer significant
// digits than their exact integer spelling. Keep plain decimal notation.
fn packet_decimal(value: f32) -> u8[>..] {
    let exact = lane_decimal(value);
    var rounded = str(exact);
    if value > -16777216.0 && value < 16777216.0 { return rounded; }
    let sign: i64 = if value < 0.0 { 1 } else { 0 };
    for digits in 1..min(10,exact.len-sign) {
        let end = sign+digits;
        rounded.clear();
        rounded.append(exact[..end]);
        if exact[end] >= '5' {
            var j = end;
            while j > sign && rounded[j-1] == '9' {
                rounded[j-1] = '0';
                j -= 1;
            }
            if j == sign {
                rounded[sign] = '1';
                rounded.push('0');
            } else { rounded[j-1] += 1; }
        }
        for _ in exact.len-end { rounded.push('0'); }
        let v,ok = parse_flt(rounded);
        if ok && v as! f32 == value { return rounded; }
    }
    rounded.clear();
    rounded.append(exact);
    return rounded;
}

fn packet_issue(d: FrameIssue&, p: const f32[:], field: const u8[:], at: i64,
                expected: const u8[:], cause: const u8[:], length: i64 = -1) -> bool {
    d.lane = at;
    d.message.append(d.path);
    if field.len > 0 {
        if field[0] != '[' { d.message.push('.'); }
        d.message.append(field);
    }
    format(d.message," at frame lane ",at,": expected ",expected,", got ");
    if length >= 0 { format(d.message,length," lanes"); }
    else if at >= p.len { d.message.append("missing"); }
    else if !is_finite_f32(p[at]) {
        if p[at] != p[at] { d.message.append("NaN"); }
        else { d.message.append(if p[at] < 0.0 { "-inf" } else { "inf" }); }
    } else { d.message.append(packet_decimal(p[at])); }
    d.cause.append(cause);
    return false;
}

fn packet_count(d: FrameIssue&, p: const f32[:], field: const u8[:], at: i64, maximum: i64) -> bool {
    let _,ok = check_count(p,at,maximum);
    if ok { return true; }
    if at >= p.len { return packet_issue(d,p,field,at,"a float32 lane",BAD_FRAME); }
    return packet_issue(d,p,field,at,str("a whole number in 0..=",maximum),BAD_COUNT);
}

fn packet_values(d: FrameIssue&, p: const f32[:], field: const u8[:], first: i64,
                 width: i64, components: const u8[:] = "", scalar: bool = false) -> bool {
    if first > p.len && width == 0 {
        return packet_issue(d,p,str(field,"[0]"),first,"a finite float32",BAD_FRAME);
    }
    for i in width {
        let at = first+i;
        if at < p.len && is_finite_f32(p[at]) { continue; }
        var name: u8[>..] = [];
        name.append(field);
        if i < components.len {
            name.push('.');
            name.push(components[i]);
        } else if !scalar { format(name,"[",i,"]"); }
        return packet_issue(d,p,name,at,if scalar && at >= p.len { "a float32 lane" } else { "a finite float32" },BAD_FRAME);
    }
    return true;
}

fn packet_within(d: FrameIssue&, p: const f32[:], field: const u8[:], first: i64,
                 size: i64, limit: i64, cause: const u8[:]) -> bool {
    if first+size <= limit { return true; }
    return packet_issue(d,p,field,first,str("a record ending by lane ",limit),cause,size);
}

fn packet_exhausted(d: FrameIssue&, p: const f32[:], at: i64, end: i64, cause: const u8[:]) -> bool {
    if at == end { return true; }
    return packet_issue(d,p,"",min(at,end),str("section ending at lane ",end),cause,at);
}

recursive fn packet_fields(d: FrameIssue&, p: const f32[:], cat: const Catalog&,
                           base: i64, fields: const PacketField[:]) -> bool {
    for field in fields {
        let at = base+field.offset;
        let kind = field.kind;
        let key = field.name;
        if kind == "size" || kind == "schema" || kind == "magic" { continue; }
        if kind == "reference" {
            let n = if field.target == "mesh" { cat.meshes.len }
                    else if field.target == "material" { cat.materials.len }
                    else { cat.sounds.len };
            if n == 0 && at < p.len {
                let why = if field.target == "mesh" { "game drew a mesh with no meshes in the catalog" }
                          else if field.target == "material" { "game used a material with no materials in the catalog" }
                          else { "game played a sound with no sounds in the catalog" };
                return packet_issue(d,p,key,at,"an index in a nonempty catalog",why);
            }
            if !packet_count(d,p,key,at,n-1) { return false; }
        } else if kind == "optional" {
            let n = field.width-1;
            let count,ok = check_count(p,at,n);
            if !ok { return packet_count(d,p,str(key,".count"),at,n); }
            if count != 0 && count != n {
                return packet_issue(d,p,str(key,".count"),at,str("0 or ",n),"draw parameters must contain zero or four lanes");
            }
            if !packet_values(d,p,key,at+1,n) { return false; }
        } else if field.relative >= 0 {
            // Generated references always point to earlier checked counts.
            var limit = p[base+field.relative] as! i64;
            if field.subtract >= 0 { limit -= p[base+field.subtract] as! i64; }
            if !packet_count(d,p,key,at,limit) { return false; }
        } else if field.limit >= 0 {
            if !packet_count(d,p,key,at,field.limit) { return false; }
            let n = p[at] as! i64;
            if kind == "tail" {
                if !packet_values(d,p,key,d.extras,n*field.unit) { return false; }
                d.extras += n*field.unit;
            } else if kind == "children" {
                if !packet_within(d,p,key,d.children,n*DRAW_FLOATS,d.children_end,
                                  "game returned more inset draws than it counted") { return false; }
                let mark = d.path.len;
                for child in n {
                    format(d.path,".",key,"[",child,"]");
                    if !packet_fields(d,p,cat,d.children,PATHS_DRAW) { return false; }
                    d.children += DRAW_FLOATS;
                    d.path.resize(mark,0);
                }
            }
        } else if !packet_values(d,p,key,at,field.width,field.components,field.width == 1) { return false; }
    }
    return true;
}

fn packet_section(d: FrameIssue&, p: const f32[:], cat: const Catalog&,
                  s: const PacketSection&, first: i64, end: i64) -> bool {
    d.path.clear();
    d.path.append(s.name);
    let mark = d.path.len;
    if s.slot == HDR_INSET_DRAW_COUNT {
        return packet_exhausted(d,p,d.children,end,"game returned inset draws that do not match");
    }
    if s.slot == HDR_STATE_COUNT || s.slot == HDR_PREFERENCE_COUNT {
        return packet_values(d,p,"",first,end-first);
    }
    var at = first;
    for i in p[s.slot] as! i64 {
        format(d.path,"[",i,"]");
        if s.lanes >= 0 && !packet_within(d,p,"",at,s.width,end,s.truncated) { return false; }
        if !packet_fields(d,p,cat,at,s.fields) { return false; }
        let base = at;
        at += s.width;
        if s.slot == HDR_SOLID_COUNT {
            if !packet_count(d,p,"faces.count",base,MAX_SOLID_FACES) { return false; }
            let n = p[base] as! i64;
            if n < 4 { return packet_issue(d,p,"faces.count",base,"at least 4",s.invalid); }
            if !packet_within(d,p,"faces",at,n*SOLID_FACE_FLOATS,end,s.invalid) { return false; }
            let parent = d.path.len;
            for child in n {
                format(d.path,".faces[",child,"]");
                if !packet_fields(d,p,cat,at,PATHS_SOLID_FACE) { return false; }
                d.path.resize(parent,0);
                at += SOLID_FACE_FLOATS;
            }
        } else if s.lanes >= 0 {
            let ui = s.slot == HDR_UI_COUNT;
            let name = if ui { "text" } else { "values" };
            let n = if ui { p[base+LANE_UI_NODE_TEXT_LENGTH] as! i64 }
                    else if s.slot == HDR_FIELD_COUNT {
                        (p[base+LANE_FIELD_COLUMNS] as! i64)*(p[base+LANE_FIELD_ROWS] as! i64)
                    } else { p[base+LANE_SERVICE_REQUEST_VALUE_COUNT] as! i64 };
            if !packet_within(d,p,name,at,n,end,s.invalid) || !packet_values(d,p,name,at,n) { return false; }
            at += n;
        }
        d.path.resize(mark,0);
    }
    return packet_exhausted(d,p,at,end,s.mismatch);
}

// Use this same bounded walk for provenance lookup. Only attach the
// annotation after every section, including the final length, checks out.
fn packet_extensions(d: FrameIssue&, p: const f32[:], start: i64, lane: i64, origin: u8[>..]&) -> bool {
    d.path.clear();
    d.path.append("extensions");
    if start >= p.len { return packet_exhausted(d,p,start,p.len,BAD_FRAME); }
    if p[start] != EXTENSIONS_MARKER {
        return packet_issue(d,p,"marker",start,str(EXTENSIONS_MARKER as! i64),BAD_FRAME);
    }
    if !packet_count(d,p,"count",start+1,MAX_EXTENSIONS) { return false; }
    var seen = false;
    var at = start+2;
    let mark = d.path.len;
    for i in p[start+1] as! i64 {
        format(d.path,"[",i,"]");
        if !packet_count(d,p,"tag",at,MAX_EXTENSION_TAG) {
            if at+2 > p.len { d.cause.clear(); d.cause.append("game returned invalid extension sections"); }
            return false;
        }
        let private_tag = p[at] == (PROVENANCE_TAG as f32);
        let limit = if private_tag { MAX_PROVENANCE_LANES } else { MAX_EXTENSION_LANES };
        if !packet_count(d,p,"length",at+1,limit) {
            if at+2 > p.len { d.cause.clear(); d.cause.append("game returned invalid extension sections"); }
            return false;
        }
        let n = p[at+1] as! i64;
        at += 2;
        if !packet_values(d,p,"values",at,n) {
            if at+n > p.len { d.cause.clear(); d.cause.append("game returned invalid extension sections"); }
            return false;
        }
        if private_tag {
            if seen || !read_packet_origin(p[at..at+n],start,lane,origin) {
                let why = if seen { "duplicate development provenance" } else { "invalid development provenance" };
                return packet_issue(d,p,"provenance",at,"one bounded version-1 provenance JSON object",why,n);
            }
            seen = true;
        }
        at += n;
        d.path.resize(mark,0);
    }
    return packet_exhausted(d,p,at,p.len,BAD_FRAME);
}

fn packet_ranges(d: FrameIssue&, p: const f32[:], schema: i64, offsets: i64[>..]&) -> bool {
    d.path.append("header");
    if p.len == 0 { return packet_issue(d,p,"magic",0,"a float32 lane",BAD_HEADER); }
    if p[0] != PACKET_MAGIC { return packet_issue(d,p,"magic",0,str(PACKET_MAGIC as! i64),BAD_HEADER); }
    if p.len == 1 { return packet_issue(d,p,"schema",1,"a float32 lane",BAD_HEADER); }
    if p[1] != (schema as f32) { return packet_issue(d,p,"schema",1,str(schema),BAD_HEADER); }
    // Size lanes precede other fields in the decoder, in header order.
    for field in PATHS_HEADER {
        if field.kind != "size" { continue; }
        for s in PACKET_SECTIONS {
            if field.offset == s.slot || field.offset == s.lanes {
                let max_size = if field.offset == s.slot { s.maximum } else { s.max_lanes };
                if !packet_count(d,p,field.name,field.offset,max_size) { return false; }
                break;
            }
        }
    }
    var cursor = PACKET_HEADER_FLOATS;
    for s in PACKET_SECTIONS {
        offsets.push(cursor);
        if s.slot == HDR_INSET_DRAW_COUNT { d.children = cursor; }
        if s.lanes >= 0 { cursor += p[s.lanes] as! i64; }
        else { cursor += (p[s.slot] as! i64)*s.width; }
        if s.slot == HDR_INSET_DRAW_COUNT { d.children_end = cursor; }
    }
    offsets.push(cursor);
    d.extras = cursor;
    return true;
}

fn packet_body(d: FrameIssue&, p: const f32[:], cat: const Catalog&, offsets: const i64[:]) -> bool {
    if !packet_fields(d,p,cat,0,PATHS_HEADER) { return false; }
    for s,i in PACKET_SECTIONS {
        if !packet_section(d,p,cat,s,offsets[i],offsets[i+1]) { return false; }
    }
    return true;
}

// The fast decoder checks the overall length, finiteness, tails and
// extensions before individual fields. Preserve that order for the root
// cause, even when the field walk identifies an earlier bad lane.
fn packet_preflight(d: FrameIssue&, p: const f32[:], offsets: const i64[:]) {
    var start = offsets[offsets.len-1];
    let truncated = start > p.len || !all_f32_finite(p);
    if truncated {
        d.cause.clear();
        d.cause.append(BAD_FRAME);
    }
    if start > p.len { return; }
    for s,i in PACKET_SECTIONS {
        if s.slot != HDR_DRAW_COUNT && s.slot != HDR_INSET_DRAW_COUNT { continue; }
        for j in p[s.slot] as! i64 {
            let n,ok = check_count(p,offsets[i]+j*DRAW_FLOATS+LANE_DRAW_EXTRA,MAX_DRAW_EXTRA);
            if !ok {
                if !truncated { d.cause.clear(); d.cause.append(BAD_COUNT); }
                return;
            }
            start += 4*n;
        }
    }
    if start > p.len {
        d.cause.clear();
        d.cause.append(BAD_FRAME);
    }
    if start >= p.len { return; }
    // Never scan for a marker. A value in the packet can equal it.
    var origin: u8[>..] = [];
    var probe = FrameIssue {};
    if packet_extensions(probe,p,start,d.lane,origin) {
        d.message.append(origin);
    } else if !truncated {
        d.cause.clear();
        d.cause.append(probe.cause);
    }
}

fn explain_rejection(p: const f32[:], schema: i64, cat: const Catalog&, err: u8[>..]&) -> bool {
    var d = FrameIssue {};
    var offsets: i64[>..] = [];
    if packet_ranges(d,p,schema,offsets) {
        if !packet_body(d,p,cat,offsets) {
            packet_preflight(d,p,offsets);
        } else {
            var ignored: u8[>..] = [];
            // Semantic render errors keep their specific renderer diagnostic.
            if packet_extensions(d,p,d.extras,-1,ignored) { return false; }
            if !all_f32_finite(p) { d.cause.clear(); d.cause.append(BAD_FRAME); }
        }
    }
    if d.lane < 0 { return false; }
    err.clear();
    format(err,d.message,": ",if p.len < PACKET_HEADER_FLOATS { BAD_HEADER } else { d.cause[..] });
    return true;
}
