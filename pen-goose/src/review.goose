// Standalone visual review. The persisted results are also the source of
// the HTML, so reopening a previous run never needs the game or compiler.
import std;
import os;
import json;
import json_parse;
import text_util;
import globs;
import assets;
import launcher;
import http;

fn html_escape(out: u8[>..]&, value: const u8[:]) {
    for ch in value {
        if ch == '&' { out.append("&amp;"); }
        else if ch == '<' { out.append("&lt;"); }
        else if ch == '>' { out.append("&gt;"); }
        else if ch == '"' { out.append("&quot;"); }
        else if ch == 39 { out.append("&#39;"); }
        else { out.push(ch); }
    }
}

fn image_link(html: u8[>..]&, path: const u8[:], label: const u8[:]) {
    var url: u8[>..] = [];
    let hex = "0123456789ABCDEF";
    for ch in path {
        if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
           (ch >= '0' && ch <= '9') || contains("-_./~",ch) { url.push(ch); }
        else {
            url.push('%');
            url.push(hex[(ch >> 4) as i64]);
            url.push(hex[(ch & 15) as i64]);
        }
    }
    format(html,"<a href=\"",url,"\"><img src=\"",url,"\" alt=\"",label,"\"></a>");
}

fn review_entry(item: json::Node&, html: u8[>..]&) -> bool,bool {
    let name,n = json::as_string(json::member(item,"scenario"));
    let file,f = json::as_string(json::member(item,"file"));
    let about,a = json::as_string(json::member(item,"about"));
    let status,s = json::as_string(json::member(item,"status"));
    let summary,t = json::as_string(json::member(item,"summary"));
    if !(n && f && a && s && t && visual_component(name) && visual_file(file)) { return false,false; }
    let passed = status == "Passed";
    let failed = status == "Failed";
    let missing = status == "Missing";
    let updated = status == "Updated";
    let passing = passed || updated;
    if !(passing || failed || missing || status == "Resized") { return false,false; }
    let label = if passed { "passed" } else if failed { "failed" } else if missing { "no golden image" }
                else if updated { "updated" } else { "another size" };
    let id = str(name,"/",file);
    let stem = id[..id.len-4];
    var escaped: u8[>..] = [];
    html_escape(escaped,id);
    let style = if passing { "passing" } else { "failing" };
    format(html,"<section class=\"shot ",style,"\" data-id=\"",escaped,"\">\n<h2>",escaped,
           " <span class=status>",label,"</span></h2>\n<p>");
    html_escape(html,about);
    html.append("<br>");
    html_escape(html,summary);
    html.append("</p>\n<div class=images>\n<figure>");
    if missing { html.append("<div class=none>no golden image</div>"); }
    else { image_link(html,str(stem,".golden.png"),"golden"); }
    html.append("<figcaption>golden</figcaption></figure>\n<figure>");
    image_link(html,id,"shot");
    html.append("<figcaption>this run</figcaption></figure>\n<figure>");
    if (passed || failed) && find(summary,"largest 0.0%") < 0 {
        image_link(html,str(stem,".diff.png"),"difference");
    } else { html.append("<div class=none>no difference image</div>"); }
    html.append("<figcaption>difference, 4x</figcaption></figure>\n</div>\n");
    html.append("<button class=accept>Accept as the golden image</button>\n</section>\n");
    return true,passing;
}

fn review_page(out: const u8[:], results: const u8[:], ids: PathSet&) -> bool {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(results,doc,decoded);
    let threshold,valid = json::as_f64(json::member(root,"threshold"));
    let shots = json::member(root,"shots");
    if !valid || !(threshold >= 0.0 && threshold <= 1.0) || !shots || !json_is_arr(shots) {
        write_stderr("invalid review.json\n"); return false;
    }
    var sections: u8[>..] = [];
    var total: i64 = 0;
    var failing: i64 = 0;
    var item = shots.first;
    while item {
        let ok,passing = review_entry(item,sections);
        if !ok { write_stderr("invalid review entry\n"); return false; }
        let scenario,_ = json::as_string(json::member(item,"scenario"));
        let file,_ = json::as_string(json::member(item,"file"));
        add_path(ids,str(scenario,"/",file));
        if !passing { failing += 1; }
        total += 1;
        item .= item.next;
    }
    var html: u8[>..] = [];
    html.append(embed_file("../out/review-STYLE.html"));
    format(html,"<h1>Golden images</h1>\n<p>",total," shots, ",failing," not passing (RMSE threshold ");
    format_flt(html,threshold*100.0,2);
    html.append("%). <label><input type=checkbox id=failing");
    if failing > 0 { html.append(" checked"); }
    html.append("> only those not passing</label></p>\n<p id=offline hidden>Opened as a file: ");
    html.append("<code>pen test --review</code> serves this page with buttons that accept a shot as its golden image, ");
    html.append("or <code>pen test --update --only SCENARIO</code> accepts a scenario's.</p>\n");
    html.append(sections);
    html.append(embed_file("../out/review-SCRIPT.html"));
    return write_file_atomic(str(out,"/review.html"),html);
}

fn accept_shots(body: const u8[:], ids: const PathSet&, out: const u8[:], golden: const u8[:]) {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(body,doc,decoded);
    let list = json::member(root,"shots");
    if !list || !json_is_arr(list) {
        http_text("400 Bad Request","expected an array of shots");
        return;
    }
    // Validate the entire selection against the displayed run before writing.
    var selected = PathSet {};
    var item = list.first;
    while item {
        let id,ok = json::as_string(item);
        if !ok || !has_path(ids,id) {
            http_text("400 Bad Request","unknown shot in this run");
            return;
        }
        add_path(selected,id);
        item .= item.next;
    }
    var reply = str("accepted ");
    for i in selected.names.len {
        let id = file_key(selected,i);
        let target = str(golden,"/",id);
        let preview = str(out,"/",id[..id.len-4],".golden.png");
        var source: u8[>..] = [];
        var dir: u8[>..] = [];
        var data: u8[>..] = [];
        if !resolve_path(str(out,"/",id),source) || !within_root(source,out) ||
           !read_file(source,data) || !ensure_directory(path_dir(target)) ||
           !resolve_path(path_dir(target),dir) || !within_root(dir,golden) ||
           !write_file_atomic(target,data) || !write_file_atomic(preview,data) {
            http_text("400 Bad Request",str("could not accept ",id));
            return;
        }
        if i > 0 { reply.append(", "); }
        reply.append(id);
        write_stderr(str("review: accepted ",id," as ",target,"\n"));
    }
    http_text("200 OK",reply);
}

fn serve_review(choice: u32, ids: const PathSet&, out: const u8[:], golden: const u8[:]) -> i64 {
    if ids.names.len == 0 { write_stderr("the run took no shots to review\n"); return 1; }
    let port = local_open(choice,"review");
    if port == 0 { return 1; }
    while true {
        var req = LocalRequest {};
        let live,ready = local_request(port,req);
        if !live { break; }
        if !ready { continue; }
        if req.path[..] == "accept" {
            if req.method[..] != "POST" { http_text("405 Method Not Allowed","accept takes a POST"); }
            else if !req.own_origin || !req.json_body {
                http_text("403 Forbidden","accepting takes JSON from this server's own page");
            } else { accept_shots(req.body,ids,out,golden); }
        } else if req.method[..] != "GET" {
            http_text("405 Method Not Allowed","GET, or POST to /accept");
        } else if req.path.len == 0 || req.path[..] == "review.html" {
            http_file(out,"review.html","text/html; charset=utf-8");
        } else if ends_with(req.path,".png") {
            http_file(out,req.path,"image/png");
        } else { http_text("404 Not Found","file unavailable"); }
    }
    return 0;
}
