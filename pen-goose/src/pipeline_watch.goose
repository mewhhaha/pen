// Content changes drive the live pipeline. Metadata only tells us which
// files need hashing. A save without an edit leaves every recipe idle.
import std;
import os;
import protocol;
import pipeline_graph;
import globs;
import file_stats;
import launcher;
import sha256;

fn source_roots(g: const AssetPipeline&, root: const u8[:], globs: PathSet&, roots: PathSet&) {
    for s in g.steps { step_list(g,s.sources,globs); }
    var dirs = PathSet {};
    var deep: bool[>..] = [];
    glob_roots(globs,dirs,deep);
    for _,i in dirs.names {
        let path = file_key(dirs,i);
        var covered = false;
        for _,j in dirs.names {
            if i == j { continue; }
            let parent = file_key(dirs,j);
            if parent.len == 0 || within_root(path,parent) { covered = true; break; }
        }
        if covered { continue; }
        if path.len == 0 { add_path(roots,root); }
        else { add_path(roots,str(root,"/",path)); }
    }
}

fn flag_recipes(g: const AssetPipeline&, file: const u8[:], due: bool[:]) {
    for step,index in g.steps {
        if step_matches(g,step.sources,file) { due[index] = true; }
    }
}

fn digest_changed(a: const Sha256Digest&, b: const Sha256Digest&) -> bool {
    for i in 32 { if a.bytes[i] != b.bytes[i] { return true; } }
    return false;
}

// Merge the two sorted file sets. New and removed names are changes too.
// Do not replace the baseline until the complete new set can be read.
fn update_sources(g: const AssetPipeline&, root: const u8[:], known: FileList&, current: const FileList&,
                  previous: Sha256Digest[>..]&, due: bool[:], initial: bool) -> bool {
    var values: Sha256Digest[>..] = [];
    var changed = PathSet {};
    var i: i64 = 0;
    for item,j in current.entries {
        let path = stat_name(current,j);
        while i < known.entries.len && compare(stat_name(known,i),path) < 0 {
            add_path(changed,stat_name(known,i));
            i += 1;
        }
        let existed = i < known.entries.len && stat_name(known,i) == path;
        if existed && stat_field(current,item.stamp) == stat_field(known,known.entries[i].stamp) {
            values.push(previous[i]);
        } else {
            var bytes: u8[>..] = [];
            if !read_file(str(root,"/",path),bytes) { return false; }
            let digest = sha256_bytes(bytes);
            values.push(digest);
            if !initial && (!existed || digest_changed(previous[i],digest)) { add_path(changed,path); }
        }
        if existed { i += 1; }
    }
    while i < known.entries.len { add_path(changed,stat_name(known,i)); i += 1; }
    for _,j in changed.names { flag_recipes(g,file_key(changed,j),due); }
    known.raw.clear();
    known.raw.append(current.raw);
    known.entries.clear();
    known.entries.append(current.entries);
    previous.clear();
    previous.append(values);
    return true;
}

fn watch_assets<Run>(g: const AssetPipeline&, root: const u8[:]) -> bool {
    var globs = PathSet {};
    var roots = PathSet {};
    source_roots(g,root,globs,roots);
    var known = FileList {};
    var current = FileList {};
    var last: u8[>..] = [];
    var hashes: Sha256Digest[>..] = [];
    var due: bool[>..] = [];
    due.resize(g.steps.len,false);
    var initial = true;
    while true {
        if !collect_stats(roots,current) { return pipeline_error("cannot watch recipe sources"); }
        if current.stopped { return true; }
        if initial || current.raw[..] != known.raw[..] {
            if !initial && last[..] != current.raw[..] {
                last.clear();
                last.append(current.raw);
                sleep_ms(250);
                continue;
            }
            if !index_stats(current,root,globs) { return pipeline_error("cannot read file metadata"); }
            if !update_sources(g,root,known,current,hashes,due,initial) {
                sleep_ms(250);
                continue;
            }
        }
        if initial {
            write_stderr(str("pipeline: watching ",g.steps.len," recipes in ",root,"/pipeline.json\n"));
            initial = false;
        }
        var ran = false;
        for index,pos in g.order {
            if due[index] {
                due[index] = false;
                Run(pos);
                // Check edits made during the build before picking another
                // step. Newly written inputs can now trigger their readers.
                ran = true;
                break;
            }
        }
        if !ran { sleep_ms(200); }
    }
    return true;
}
