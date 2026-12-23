// `pen live` drives a running development session from another program.
// A request is a file of script steps in the checkout's .pen/live. The
// session claims it between two turns, plays the steps with its usual
// script runner and answers with one JSON file. Files need no port, and
// only something that can already write the checkout can send one.
import std;
import os;
import json;
import assets;
import protocol;
import packets;
import png;
import dev_log;
import text_util;
import script;
import ui_dump;
import ui_tree;
import remote_client;
import extensions;
import render;

const LIVE_REQUEST: const u8[:] = ".steps";
// A sheet stays readable at one glance and bounded for a long film.
const FILM_CELLS: i64 = 24;
const FILM_COLUMNS: i64 = 4;
const FILM_CELL_WIDTH: i64 = 320;
const FILM_FILES: i64 = 600;

// The player marks a point or an area, independently of any request.
struct PlayerMark {
    x: f32, y: f32, w: f32, h: f32,
    name: StrSpan,
}

root struct LiveControl {
    on: bool = false,
    project: u8[>..] = [],
    dir: u8[>..] = [],
    shots: u8[>..] = [],
    dev: u8[>..] = [],
    id: u8[>..] = [],
    active: bool = false,
    reads: i64 = 0,
    log_from: i64 = 0,
    error: u8[>..] = [],
    captures: u8[>..] = [],
    answers: u8[>..] = [],
    build: u8[>..] = [],
    // The last request ended early, so its film must stop.
    dropped: bool = false,
    asked: bool = false,
    asks: i64 = 0,
    question: u8[>..] = [],
    mark_count: i64 = 0,
    mark_names: u8[>..] = [],
    wanted: PlayerMark[>..] = [],
    // Marks wait here until a reply has delivered them.
    marks: u8[>..] = [],
    pointer: f32[2] = [0.0;2],
    // The player starts a film with its interval and stops it with -1.
    film: i64 = 0,
}

root struct Film {
    on: bool = false,
    player: bool = false,
    name: u8[>..] = [],
    path: u8[>..] = [],
    every: i64 = 0,
    start: i64 = 0,
    taken: i64 = 0,
    // Halve the sheet's rate whenever it fills.
    stride: i64 = 1,
    cell_w: i64 = 0,
    cell_h: i64 = 0,
    cells: u8[>..] = [],
    frames: i64[>..] = [],
}

fn live_text(out: u8[>..]&, key: const u8[:], value: const u8[:]) {
    format(out,",\"",key,"\":");
    json::format_string(out,value);
}

fn live_item(list: u8[>..]&, item: const u8[:]) {
    if list.len > 0 { list.push(','); }
    list.append(item);
}

fn live_open(live: LiveControl&, project: const u8[:], dev: const u8[:]) -> bool {
    live.project.append(project);
    path_join(project,".pen/live",live.dir);
    path_join(project,".pen/shots",live.shots);
    live.dev.append(dev);
    if !ensure_directory(live.dir) { return false; }
    // Requests from before this session were meant for another game.
    var names: u8[>..] = [];
    if !list_dir(live.dir,names) { return false; }
    for name in split(names,'\n') {
        if ends_with(name,LIVE_REQUEST) || ends_with(name,".json") || ends_with(name,".cancel") { let _ = delete_file(str(live.dir,"/",name)); }
    }
    live.on = write_file_atomic(str(live.dir,"/session"),dev);
    return live.on;
}

fn live_close(live: LiveControl&) {
    if live.on { let _ = delete_file(str(live.dir,"/session")); }
}

fn live_reply(live: LiveControl&, paused: bool, frame: i64, width: i64, height: i64) {
    var out: u8[>..] = [];
    format(out,"{\"ok\":",if live.error.len == 0 { "true" } else { "false" },
           ",\"frame\":",frame,",\"paused\":",if paused { "true" } else { "false" },
           ",\"size\":[",width,",",height,"]");
    if live.error.len > 0 { live_text(out,"error",live.error); }
    if live.build.len > 0 { format(out,",\"build\":",live.build); }
    if live.captures.len > 0 { format(out,",\"captures\":[",live.captures,"]"); }
    if live.marks.len > 0 { format(out,",\"marks\":[",live.marks,"]"); }
    if live.answers.len > 0 { format(out,",\"answers\":[",live.answers,"]"); }
    var lines: u8[>..] = [];
    for n in max(live.log_from,process_log.next-LOG_KEEP)..process_log.next {
        let line = process_log.lines[n%LOG_KEEP];
        var item: u8[>..] = [];
        json::format_string(item,str(if line.error { "error: " } else { "" },
                                    process_log.text[line.offset..line.offset+line.size]));
        live_item(lines,item);
    }
    if lines.len > 0 { format(out,",\"log\":[",lines,"]"); }
    out.append("}\n");
    if !write_file_atomic(str(live.dir,"/",live.id,".json"),out) { write_stderr("live: could not answer\n"); }
    live.log_from = process_log.next;
    live.marks.clear();
    live.active = false;
}

// Claim at most one request while no other script is running.
fn live_poll(live: LiveControl&, sc: ScriptRunner&, width: i64, height: i64, frame: i64) {
    if !live.on { return; }
    if live.active {
        // A client that stopped waiting must not block the next one.
        let gone = str(live.dir,"/",live.id,".cancel");
        if file_exists(gone) {
            let _ = delete_file(gone);
            script_clear(sc);
            live.active = false;
            live.dropped = true;
        } else if sc.held != STEP_MARK { return; }
    } else if !script_done(sc) { return; }
    var names: u8[>..] = [];
    if !list_dir(live.dir,names) { return; }
    for name in split(names,'\n') {
        if !ends_with(name,LIVE_REQUEST) { continue; }
        let path = str(live.dir,"/",name);
        var steps: u8[>..] = [];
        if !read_file(path,steps) || !delete_file(path) { continue; }
        if live.active {
            // The player may never answer. Any later request goes first.
            live.error.append("another request took over");
            live.dropped = true;
            live_reply(live,sc.paused,frame,width,height);
        }
        live.id.clear();
        live.id.append(name[..name.len-LIVE_REQUEST.len]);
        live.active = true;
        live.asked = false;
        live.error.clear();
        live.captures.clear();
        live.answers.clear();
        live.build.clear();
        script_clear(sc);
        var valid = true;
        // The declarations may have changed since the last request.
        var decl = Declarations {};
        if !read_declarations(decl,live.project,live.error) { live_reply(live,sc.paused,frame,width,height); return; }
        // Parse everything before running the first step.
        var parsed = ScriptBuilder { steps: sc.steps, text: sc.text };
        for step in split(steps,'\n') {
            if valid && !script_add_token(parsed,decl,step,live.error) { valid = false; }
        }
        if !valid {
            script_clear(sc);
            live_reply(live,sc.paused,frame,width,height);
        }
        return;
    }
}

// The compiler answers after it has compared the sources once more, so an
// edit saved just before this step is always part of the answer.
fn live_built(live: LiveControl&, sc: ScriptRunner&, build: i64, art: i64, refused: const u8[:]) {
    if !live.on { script_answered(sc); return; }
    if !live.asked {
        // Each step needs its own answer, also within one request.
        live.asks += 1;
        live.question.clear();
        format(live.question,live.id,"-",live.asks);
        live.asked = write_file_atomic(str(live.dev,"/ask"),live.question);
        return;
    }
    var raw: u8[>..] = [];
    if !read_file(str(live.dev,"/answer"),raw) { return; }
    let head,rest,ok = split_once(raw,'\n');
    if !ok { return; }
    let words = split(head,' ');
    if words.len != 3 || words[0] != live.question[..] { return; }
    let revision,_ = parse_int(words[1]);
    let assets,_ = parse_int(words[2]);
    if build < revision || art < assets { return; }
    let why = if rest.len > 0 { rest } else { refused };
    live.build.clear();
    format(live.build,"{\"ok\":",if why.len == 0 { "true" } else { "false" });
    if why.len > 0 {
        live_text(live.build,"message",why);
        if live.error.len == 0 { live.error.append("the last edit was not accepted, the game keeps running without it"); }
    }
    live.build.push('}');
    live.asked = false;
    script_answered(sc);
}

fn live_mark(live: LiveControl&, name: const u8[:], x: f32, y: f32, w: f32, h: f32) -> bool {
    let named = if name.len > 0 { name } else { "mark" };
    if !live.on || !live_name(named) || live.wanted.len >= 16 { return false; }
    // Several marks can wait for one reply.
    live.mark_count += 1;
    let at = live.mark_names.len;
    format(live.mark_names,named,"-",live.mark_count);
    live.wanted.push(PlayerMark { x: x, y: y, w: w, h: h, name: StrSpan { start: at, len: live.mark_names.len-at } });
    return true;
}

// The game could not finish this frame, so the steps after it mean nothing.
fn live_stop(live: LiveControl&, sc: ScriptRunner&, why: const u8[:]) {
    if !live.active { return; }
    if live.error.len == 0 { live.error.append(why); }
    script_clear(sc);
}

fn live_name(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 128 || name[0] == '.' { return false; }
    for c in name { if c == '/' || c == 92 || c < 32 { return false; } }
    return true;
}

fn pixel(image: Framebuffer&, x: i64, y: i64) {
    if x < 0 || y < 0 || x >= image.width || y >= image.height { return; }
    let at = (y*image.width+x)*4;
    image.rgba[at] = 255; image.rgba[at+1] = 176; image.rgba[at+2] = 32; image.rgba[at+3] = 255;
}

fn outline_area(image: Framebuffer&, x: i64, y: i64, w: i64, h: i64) {
    for t in 2 {
        for i in w+2*t+2 { pixel(image,x-1-t+i,y-1-t); pixel(image,x-1-t+i,y+h+t); }
        for i in h+2*t+2 { pixel(image,x-1-t,y-1-t+i); pixel(image,x+w+t,y-1-t+i); }
    }
}

fn crop_picture(image: const Framebuffer&, x: i64, y: i64, w: i64, h: i64, out: Framebuffer&) {
    out.width = w;
    out.height = h;
    out.rgba.clear();
    for row in h {
        let at = ((y+row)*image.width+x)*4;
        out.rgba.append(image.rgba[at..at+w*4]);
    }
}

// Save an area, or the surroundings of a point with the point outlined,
// and describe the interface below it. All coordinates are in pixels.
fn capture_area(image: const Framebuffer&, path: const u8[:], px: f32, py: f32, pw: f32, ph: f32,
                packet: const f32[:], lay: const PacketLayout&, frame: i64, item: u8[>..]&) -> bool {
    let area = pw >= 1.0 && ph >= 1.0;
    let ex = clamp(px,0.0,image.width as f32) as! i64;
    let ey = clamp(py,0.0,image.height as f32) as! i64;
    let ew = clamp(px+pw,0.0,image.width as f32) as! i64-ex;
    let eh = clamp(py+ph,0.0,image.height as f32) as! i64-ey;
    var crop = Framebuffer {};
    if area {
        if ew < 1 || eh < 1 { return false; }
        crop_picture(image,ex,ey,ew,eh,crop);
    } else {
        let w = max(1,min(image.width,image.width/3));
        let h = max(1,min(image.height,image.height/3));
        let x = clamp(ex-w/2,0,image.width-w);
        let y = clamp(ey-h/2,0,image.height-h);
        crop_picture(image,x,y,w,h,crop);
        outline_area(crop,ex-x-9,ey-y-9,18,18);
    }
    var bytes: u8[>..] = [];
    if !png_encode_rgba(crop.width,crop.height,crop.rgba,bytes) || !write_file_atomic(path,bytes) { return false; }
    format(item,"{\"kind\":\"",if area { "region" } else { "point" },"\"");
    live_text(item,"path",path);
    let units = PAGE_WIDTH/(image.width as f32);
    // Give back the units that click, region and point take.
    format(item,",\"frame\":",frame,",\"at\":[",px*units,",",py*units);
    if area { format(item,",",pw*units,",",ph*units); }
    item.push(']');
    let ui = packet[lay.ui_start..lay.services_start];
    var nodes: InterfaceNode[>..] = [];
    interface_nodes(ui,false,nodes);
    var found: u8[>..] = [];
    for n in nodes {
        if !n.included || !(n.w > 0.0) || !(n.h > 0.0) { continue; }
        let right = if area { px+pw } else { px };
        let bottom = if area { py+ph } else { py };
        if px >= n.x+n.w || py >= n.y+n.h || right < n.x || bottom < n.y { continue; }
        var line: u8[>..] = [];
        dump_node(line,ui,n,false);
        var one: u8[>..] = [];
        json::format_string(one,line);
        live_item(found,one);
    }
    if found.len > 0 { format(item,",\"ui\":[",found,"]"); }
    item.push('}');
    return true;
}

fn live_marks(live: LiveControl&, image: const Framebuffer&, packet: const f32[:], lay: const PacketLayout&, frame: i64) {
    for m in live.wanted {
        let name = live.mark_names[m.name.start..m.name.start+m.name.len];
        var item: u8[>..] = [];
        let path = str(live.shots,"/",name,".png");
        if ensure_directory(live.shots) && capture_area(image,path,m.x,m.y,m.w,m.h,packet,lay,frame,item) {
            live_item(live.marks,item);
            log_keep(process_log,5.0,str("marked for the agent: ",path),false);
        } else { log_keep(process_log,5.0,"could not save the mark",true); }
    }
    live.wanted.clear();
    live.mark_names.clear();
}

fn film_begin(film: Film&, dir: const u8[:], name: const u8[:], every: i64, frames_run: i64) -> bool {
    if !live_name(name) { return false; }
    film.name.clear(); film.name.append(name);
    film.path.clear(); path_join(dir,name,film.path);
    if !ensure_directory(film.path) { return false; }
    // Remove the previous take, whose last pictures may outnumber ours.
    var old: u8[>..] = [];
    if list_dir(film.path,old) {
        for file in split(old,'\n') {
            let n,ok = parse_int(if file.len == 8 { file[..4] } else { "" });
            if ok && n > 0 && ends_with(file,".png") { let _ = delete_file(str(film.path,"/",file)); }
        }
    }
    film.on = true;
    film.every = every;
    film.start = frames_run;
    film.taken = 0;
    film.stride = 1;
    film.cells.clear();
    film.frames.clear();
    return true;
}

fn film_due(film: const Film&, frames_run: i64, ran: bool) -> bool {
    return film.on && ran && film.taken < FILM_FILES && (frames_run-film.start-1)%film.every == 0;
}

fn film_picture(film: Film&, image: const Framebuffer&, frame: i64) -> bool {
    film.taken += 1;
    var bytes: u8[>..] = [];
    let number = str(10000+film.taken);
    if !png_encode_rgba(image.width,image.height,image.rgba,bytes) ||
       !write_file(str(film.path,"/",number[1..],".png"),bytes) { return false; }
    if film.taken == 1 {
        film.cell_w = min(FILM_CELL_WIDTH,image.width);
        film.cell_h = max(1,image.height*film.cell_w/image.width);
    }
    if (film.taken-1)%film.stride != 0 { return true; }
    let size = film.cell_w*film.cell_h*4;
    if film.frames.len == FILM_CELLS {
        for i in 1..FILM_CELLS/2 {
            for b in size { film.cells[i*size+b] = film.cells[2*i*size+b]; }
            film.frames[i] = film.frames[2*i];
        }
        film.cells.resize(FILM_CELLS/2*size,0);
        film.frames.resize(FILM_CELLS/2,0);
        film.stride *= 2;
        if (film.taken-1)%film.stride != 0 { return true; }
    }
    film.frames.push(frame);
    // Average the source pixels below each cell pixel.
    for y in film.cell_h {
        let y0 = y*image.height/film.cell_h;
        let y1 = max(y0+1,(y+1)*image.height/film.cell_h);
        for x in film.cell_w {
            let x0 = x*image.width/film.cell_w;
            let x1 = max(x0+1,(x+1)*image.width/film.cell_w);
            var sum: i64[3] = [0;3];
            for sy in y0..y1 {
                for sx in x0..x1 {
                    let at = (sy*image.width+sx)*4;
                    for c in 3 { sum[c] += image.rgba[at+c] as i64; }
                }
            }
            let n = (y1-y0)*(x1-x0);
            for c in 3 { film.cells.push((sum[c]/n) as! u8); }
            film.cells.push(255);
        }
    }
    return true;
}

// Join the kept cells, left to right and top to bottom.
fn film_end(film: Film&, fps: f64, item: u8[>..]&) -> bool {
    film.on = false;
    let count = film.frames.len;
    if count == 0 { return false; }
    let columns = min(FILM_COLUMNS,count);
    let rows = (count+columns-1)/columns;
    let gap: i64 = 4;
    var sheet = Framebuffer {};
    sheet.width = columns*(film.cell_w+gap)-gap;
    sheet.height = rows*(film.cell_h+gap)-gap;
    sheet.rgba.resize(sheet.width*sheet.height*4,0);
    for i in sheet.width*sheet.height { sheet.rgba[i*4+3] = 255; }
    for i in count {
        let left = i%columns*(film.cell_w+gap);
        let top = i/columns*(film.cell_h+gap);
        for y in film.cell_h {
            let from = (i*film.cell_h+y)*film.cell_w*4;
            let to = ((top+y)*sheet.width+left)*4;
            copy_from(sheet.rgba[to..to+film.cell_w*4],film.cells[from..from+film.cell_w*4]);
        }
    }
    var bytes: u8[>..] = [];
    let path = str(film.path,".png");
    if !png_encode_rgba(sheet.width,sheet.height,sheet.rgba,bytes) || !write_file_atomic(path,bytes) { return false; }
    item.append("{\"kind\":\"film\"");
    live_text(item,"path",path);
    live_text(item,"pictures",str(film.path,"/%04d.png"));
    format(item,",\"count\":",film.taken,",\"fps\":",fps/(film.every as f64),",\"columns\":",columns,",\"frames\":[");
    for f,i in film.frames { if i > 0 { item.push(','); } format(item,f); }
    item.append("]}");
    film.cells.clear();
    return true;
}

fn live_operation(line: const u8[:], request: f32[>..]&) -> i64 {
    // OPERATION[,NUMBER...][,TEXT], where the text keeps its commas.
    let name,more,given = split_once(line,',');
    var op: i64 = -1;
    for known,i in DEVTOOLS_OP_NAMES { if name == known { op = i; break; } }
    request.clear();
    request.resize(8,0.0);
    request[0] = 1.0;
    request[1] = SERVICE_DEVTOOLS as f32;
    request[2] = op as f32;
    var rest = more;
    if given {
        for i in 4 {
            let word,after,again = split_once(rest,',');
            let v,ok = parse_f64_simple(word);
            if !ok || !is_finite_f32(v as! f32) { break; }
            request[3+i] = v as! f32;
            rest = if again { after } else { "" };
        }
        utf8_to_codepoints(rest,request);
    }
    request[7] = (request.len-8) as f32;
    return op;
}

fn live_answer(live: LiveControl&, op: i64, reply: const f32[:]) {
    var text: u8[>..] = [];
    var valid = false;
    if op < 0 {
        text.append("no such operation, use one of");
        for name in DEVTOOLS_OP_NAMES { format(text," ",name); }
    }
    else if reply.len < 4 || !remote_describe(op,reply,text) { text.append("invalid answer"); }
    else { valid = reply[1] == SERVICE_STATUS_OK as f32; }
    if !valid && live.error.len == 0 { format(live.error,"ask: ",text); }
    var item: u8[>..] = [];
    json::format_string(item,text);
    live_item(live.answers,item);
}
