import std;
import os;
import transport;
import program;
import sha256;
import checkout_host;
import guest_compiler;

// Module workers run in separate directories and write only a tally and
// their own log. Keep discovery order when several finish out of order.
struct PlanJob {
    id: i64 = 0,
    conn: Connection = Connection {},
}

fn plain_count(path: const u8[:]) -> i64 {
    var bytes: u8[>..] = [];
    if !read_file(path,bytes) || bytes.len == 0 || bytes[bytes.len-1] != '\n' { return -1; }
    let count,ok = parse_int(bytes[..bytes.len-1]);
    return if ok && count >= 0 { count } else { -1 };
}

fn test_fields(row: const u8[:], c: RequestCursor&, n: i64, data: const u8[:][>..]&) -> bool {
    let end = find(row[c.pos..],"\n");
    if end <= 0 { return false; }
    let line = row[c.pos..c.pos+end];
    c.pos += end+1;
    let items = split(line,' ');
    if items.len != n { return false; }
    for item in items {
        let v,ok = parse_int(item);
        if !ok || v < 0 { return false; }
        data.push(item);
    }
    return true;
}

fn start_module(base: const u8[:], job: PlanJob&, exe: const u8[:]) -> bool {
    let folder = str(base,"/",job.id);
    let native = file_exists(str(folder,".plan"));
    let input = str(folder,"/guest.wasm");
    if !make_dir(folder) || !rename_file(str(folder,".wasm"),input) { return false; }
    var plan: u8[>..] = [];
    var words: const u8[:][>..] = [];
    if native {
        if !rename_file(str(folder,".plan"),str(folder,"/cases")) { return false; }
        words.push("--test-compiled-module");
        words.push(if job.id == 1 && !file_exists(str(base,"/2.wasm")) { "single" } else { "suite" });
    } else {
        if !read_file(str(folder,".vm"),plan) { return false; }
        var c = RequestCursor {};
        words.push("--test-module");
        words.push(field_bytes(plan,c));
        words.push(field_bytes(plan,c));
        if !c.ok || !test_fields(plan,c,2,words) || c.pos != plan.len { return false; }
    }
    return program_spawn(job.conn,exe,words,folder,str(folder,"/log"),false,true,true);
}

fn test_digest(entry: const u8[:], library: const u8[:]) -> Sha256Digest {
    var data = str(entry);
    let digest = sha256_bytes(library);
    data.append(digest.bytes);
    return sha256_bytes(data);
}

// Match the Linux test runner. Reuse a large module across filter changes,
// but keep a full suite's hundreds of temporary libraries out of the cache.
fn prepare_test_guest(dir: const u8[:], single: bool) -> bool {
    var module: u8[>..] = [];
    if !read_file("guest.wasm",module) { return false; }
    let guest = str(dir,"/guest.wasm");
    let library = str(dir,"/",GUEST_LIBRARY);
    var entry: u8[>..] = [];
    let cache = single && module.len >= 128*1024 && compiler_cache("pen/wasm/test-v1",entry);
    if cache {
        var key = str(guest_compiler.identity);
        let digest = sha256_bytes(module);
        key.append(digest.bytes);
        entry.push('/');
        let id = sha256_bytes(key);
        append_sha256_hex(entry,id);
        var saved: u8[>..] = [];
        if read_file(entry,saved) && saved.len > 32 {
            let end = saved.len-32;
            let check = test_digest(entry,saved[..end]);
            if check.bytes[..] == saved[end..] {
                return write_file(guest,module) && write_file_atomic(library,saved[..end]);
            }
        }
    }
    let input = str(dir,"/game.wasm");
    if !write_file(input,module) || !guest_build(dir,"0 ",true) || !rename_file(input,guest) { return false; }
    if cache {
        var data: u8[>..] = [];
        if read_file(library,data) {
            let digest = test_digest(entry,data);
            data.append(digest.bytes);
            let _ = write_file_atomic(entry,data);
        }
    }
    return true;
}

fn test_compiled_module(single: bool) -> bool {
    var plan: u8[>..] = [];
    if !read_file("cases",plan) || !dev_folder() || !guest_available() {
        write_stderr("test compilation requires --cli --guest-aot and Zig or a native C compiler\n");
        return false;
    }
    let dir = dev_host.work[..];
    if !prepare_test_guest(dir,single) {
        write_stderr("could not compile test module\n");
        return false;
    }
    let name = str("test-aot",PROGRAM_SUFFIX);
    let exe = str(dir,"/",name);
    if !guest_file(str(dev_host.dir,name),exe,true) { return false; }
    var passed: i64 = 0;
    var failed: i64 = 0;
    var cursor = RequestCursor {};
    while cursor.pos < plan.len {
        let entry = field_bytes(plan,cursor);
        if !cursor.ok || entry.len == 0 { return false; }
        var words: const u8[:][>..] = [];
        words.push(entry);
        if !test_fields(plan,cursor,4,words) { return false; }
        let seconds,ok = parse_int(words[4]);
        if !ok || seconds < 1 || seconds > 86400 { return false; }
        var conn = Connection {};
        if !program_spawn(conn,exe,words[..4],dir,"",false,true) { return false; }
        var status = tool_wait(conn,seconds*1000);
        if status < 0 {
            tool_kill(conn);
            let _ = program_wait(conn);
            write_stderr("execution deadline exceeded\n");
            status = 124;
        } else { program_close(conn); }
        if status == 0 { write_stderr(str("PASS ",entry,"\n")); passed += 1; }
        else { write_stderr(str("FAIL ",entry," (exit ",status,")\n")); failed += 1; }
    }
    return write_file("tally",str(passed," ",failed,"\n"));
}

fn native_checks(base: const u8[:], jobs: i64, exe: const u8[:]) -> bool {
    let path = str(base,"/native");
    if !file_exists(path) { return true; }
    var plan: u8[>..] = [];
    var cargo: u8[>..] = [];
    if !read_file(path,plan) || !find_tool("cargo",cargo) {
        write_stderr("native checkout tests require Cargo\n");
        return false;
    }
    var c = RequestCursor {};
    let project = field_bytes(plan,c);
    let limit = field_bytes(plan,c);
    let filter = field_bytes(plan,c);
    let seconds,ok = parse_int(limit);
    if !c.ok || !ok || seconds < 1 || seconds > 86400 || project.len == 0 { return false; }
    if !program_variable("PEN_EXECUTABLE",exe,true) || !program_variable("PEN_TEST_PROJECT",project,true) ||
       !program_variable("PEN_TEST_DEADLINE_SECONDS",limit,true) { return false; }
    while c.pos < plan.len {
        let manifest = field_bytes(plan,c);
        if !c.ok || !starts_with(manifest,str(project,"/")) || tool_stat(manifest).kind != 1 { return false; }
        var cmd: const u8[:][>..] = [];
        cmd.push("test");
        cmd.push("--locked");
        cmd.push("--manifest-path");
        cmd.push(manifest);
        cmd.push("--");
        if filter.len > 0 { cmd.push(filter); }
        let threads = str("--test-threads=",jobs);
        cmd.push(threads);
        if checkout_command(project,cargo,cmd,"",false,false) != 0 {
            write_stderr(str("native tests ",manifest," failed\n"));
            return false;
        }
    }
    return true;
}

fn read_tally(base: const u8[:], index: i64) -> i64,i64 {
    let folder = str(base,"/",index);
    var log: u8[>..] = [];
    if read_file(str(folder,"/log"),log) { write_stderr(log); }
    var tally: u8[>..] = [];
    var c = RequestCursor {};
    var numbers: const u8[:][>..] = [];
    if !read_file(str(folder,"/tally"),tally) || !test_fields(tally,c,2,numbers) || c.pos != tally.len {
        write_stderr(str("FAIL module ",index," (worker failed)\n"));
        return 0,1;
    }
    let passed,_ = parse_int(numbers[0]);
    let failed,_ = parse_int(numbers[1]);
    return passed,failed;
}

fn run_test_plan(base: const u8[:]) -> bool {
    if !file_exists(str(base,"/jobs")) { return true; }
    let jobs = plain_count(str(base,"/jobs"));
    var exe: u8[>..] = [];
    if jobs <= 0 || !current_program(exe) { return false; }
    var active: PlanJob[>..] = [];
    var issued: i64 = 0;
    var passed: i64 = 0;
    var failed: i64 = 0;
    let rejected = file_exists(str(base,"/rejections"));
    if rejected {
        passed = plain_count(str(base,"/rejections"));
        if passed < 0 { return false; }
    }
    var queue = true;
    var completed: bool[>..] = [];
    var shown: i64 = 0;
    while queue || active.len != 0 {
        while queue && active.len < jobs {
            if !file_exists(str(base,"/",issued+1,".wasm")) { queue = false; break; }
            issued += 1;
            var job = PlanJob { id: issued };
            if !start_module(base,job,exe) { completed.push(true); }
            else { active.push(job); completed.push(false); }
        }
        var progress = false;
        for i in active.len {
            let job = active[i];
            let code = tool_wait(job.conn,0);
            if code < 0 { continue; }
            program_close(job.conn);
            let folder = str(base,"/",job.id);
            if code != 0 { let _ = delete_file(str(folder,"/tally")); }
            let _ = delete_file(str(folder,"/guest.wasm"));
            completed[job.id-1] = true;
            active[i] = active[active.len-1];
            active.resize(active.len-1,PlanJob {});
            progress = true;
            break;
        }
        while shown < issued && completed[shown] {
            shown += 1;
            let good,bad = read_tally(base,shown);
            passed += good;
            failed += bad;
        }
        if !progress && active.len > 0 { sleep_ms(5); }
    }
    if issued > 0 || rejected { write_stderr(str("guest tests: ",passed," passed, ",failed," failed\n")); }
    return failed == 0 && native_checks(base,jobs,exe);
}
