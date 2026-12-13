// Ordered asset recipes. Paths contain checkout-relative names, including
// outputs that have not yet been built. All recipes share one string pool.
import std;
import os;
import json;
import globs;
import protocol;
import text_util;

struct AssetStep {
    name: StrSpan,
    sources: StrSpan,
    outputs: StrSpan,
    requires: StrSpan,
    options: StrSpan,
    atlas: bool,
}

root struct AssetPipeline {
    text: u8[>..] = [],
    items: StrSpan[>..] = [],
    steps: AssetStep[>..] = [],
    order: i64[>..] = [],
}

fn pipeline_error(msg: const u8[:]) -> bool {
    write_stderr(str("assets: ",msg,"\n"));
    return false;
}

fn step_string(g: const AssetPipeline&, s: StrSpan) -> const u8[:] {
    return g.text[s.start..s.start+s.len];
}

fn step_list(g: const AssetPipeline&, list: StrSpan, names: PathSet&) {
    for s in g.items[list.start..list.start+list.len] { add_path(names,step_string(g,s)); }
}

fn step_matches(g: const AssetPipeline&, list: StrSpan, path: const u8[:]) -> bool {
    for s in g.items[list.start..list.start+list.len] {
        if glob_matches(step_string(g,s),path) { return true; }
    }
    return false;
}

fn pipeline_list(g: AssetPipeline&, node: json::Node?, paths: bool) -> StrSpan {
    let first = g.items.len;
    if !node { return StrSpan {first,0}; }
    if !json_is_arr(node) { return StrSpan {first,-1}; }
    var child .= node.first;
    while child {
        let v,ok = json::as_string(child);
        if !ok || v.len == 0 || contains(v,0) || (paths && !safe_relative(v)) { return StrSpan {first,-1}; }
        g.items.push(StrSpan {g.text.len,v.len});
        g.text.append(v);
        child .= child.next;
    }
    return StrSpan {first,g.items.len-first};
}

// Pen builds serde_json with preserve_order. Keep each object in source
// order and omit insignificant whitespace before hashing the options.
recursive fn step_options(node: json::Node?, out: u8[>..]&, depth: i64) -> bool {
    if depth > 128 { return false; }
    if !node { out.append("null"); return true; }
    match node.val {
        Null => { out.append("null"); },
        Bool v => { json::format_bool(out,v.v); },
        Int v => { json::format_int(out,v.v); },
        Num v => { json::format_number(out,v.v); },
        Str v => { json::format_string(out,v.s); },
        Arr => {
            out.push('[');
            var child .= node.first;
            while child {
                if !step_options(child,out,depth+1) { return false; }
                child .= child.next;
                if child { out.push(','); }
            }
            out.push(']');
        },
        Obj => {
            out.push('{');
            var child .= node.first;
            while child {
                json::format_key(out,child.key);
                if !step_options(child,out,depth+1) { return false; }
                child .= child.next;
                if child { out.push(','); }
            }
            out.push('}');
        },
    }
    return true;
}

fn parse_steps(g: AssetPipeline&, raw: const u8[:]) -> bool {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,err = json::parse(raw,doc,decoded);
    if !root { return pipeline_error(err); }
    let recipes = json::member(root,"recipes");
    if !recipes || !json_is_arr(recipes) { return pipeline_error("expected a recipes array in pipeline.json"); }
    var item .= recipes.first;
    while item {
        let name,ok = json::as_string(json::member(item,"recipe"));
        if !ok || name.len == 0 || name[0] == '-' || contains(name,0) || contains(name,'\n') {
            return pipeline_error("invalid recipe name");
        }
        for prev in g.steps {
            if step_string(g,prev.name) == name { return pipeline_error(str("two steps are called ",name)); }
        }
        let builtin = json::member(item,"builtin");
        let kind,is_name = json::as_string(builtin);
        if builtin && (!is_name || kind != "atlas") { return pipeline_error(str("unknown built-in step ",kind)); }
        let id = StrSpan {g.text.len,name.len};
        g.text.append(name);
        let source = json::member(item,"sources");
        let reads = pipeline_list(g,source,true);
        let writes = pipeline_list(g,json::member(item,"outputs"),true);
        let needs = pipeline_list(g,json::member(item,"requires"),false);
        if !source || reads.len < 0 || writes.len < 0 || needs.len < 0 {
            return pipeline_error(str("step ",name," requires relative paths and lists of strings"));
        }
        let start = g.text.len;
        if !step_options(json::member(item,"options"),g.text,0) { return pipeline_error("invalid step options"); }
        g.steps.push(AssetStep {id,reads,writes,needs,StrSpan {start,g.text.len-start},is_name});
        item .= item.next;
    }
    return true;
}

fn order_steps(g: AssetPipeline&, root: const u8[:]) -> bool {
    var sources = PathSet {};
    for s in g.steps { step_list(g,s.sources,sources); }
    var candidates = PathSet {};
    walk_globs(root,sources,candidates);
    for _,i in sources.names {
        let pattern = file_key(sources,i);
        if literal_path(pattern) { add_path(candidates,pattern); }
    }
    let count = g.steps.len;
    // Keep an edge per reader/writer pair, regardless of how many files
    // connect them. A literal output can satisfy a glob on a clean checkout.
    var edges: bool[>..] = [];
    edges.resize(count*count,false);
    var readers: i64[>..] = [];
    var writers: i64[>..] = [];
    for _,i in candidates.names {
        let file = file_key(candidates,i);
        readers.clear();
        writers.clear();
        for s,j in g.steps {
            if step_matches(g,s.sources,file) { readers.push(j); }
            if step_matches(g,s.outputs,file) { writers.push(j); }
        }
        for r in readers {
            for w in writers {
                if r == w {
                    return pipeline_error(str("step ",step_string(g,g.steps[r].name)," reads ",file,", which it writes"));
                }
                edges[r*count+w] = true;
            }
        }
    }
    for s,w in g.steps {
        for span in g.items[s.outputs.start..s.outputs.start+s.outputs.len] {
            let path = step_string(g,span);
            if !literal_path(path) { continue; }
            for reader,r in g.steps {
                if w != r && step_matches(g,reader.sources,path) { edges[r*count+w] = true; }
            }
        }
    }
    var waiting: i64[>..] = [];
    waiting.resize(count,0);
    for r in count {
        for w in count { if edges[r*count+w] { waiting[r] += 1; } }
    }
    while g.order.len < count {
        var next: i64 = 0;
        while next < count && waiting[next] != 0 { next += 1; }
        if next == count {
            var msg = str("these steps read each other's outputs in a cycle:");
            for s,i in g.steps { if waiting[i] > 0 { format(msg," ",step_string(g,s.name)); } }
            return pipeline_error(msg);
        }
        g.order.push(next);
        waiting[next] = -1;
        for r in count { if edges[r*count+next] { waiting[r] -= 1; } }
    }
    return true;
}

fn later_output(g: const AssetPipeline&, position: i64, path: const u8[:]) -> bool {
    for index in g.order[position+1..] {
        if step_matches(g,g.steps[index].outputs,path) { return true; }
    }
    return false;
}

fn step_files(g: const AssetPipeline&, root: const u8[:], globs: StrSpan, out: PathSet&) {
    var patterns = PathSet {};
    step_list(g,globs,patterns);
    walk_globs(root,patterns,out);
}

fn load_steps(g: AssetPipeline&, root: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    if !read_file(str(root,"/pipeline.json"),raw) { return pipeline_error("this checkout has no pipeline.json"); }
    return parse_steps(g,raw) && order_steps(g,root);
}
