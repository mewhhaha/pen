import std;
import os;
import transport;
import cli;
import codec;
import program;
import launch;
import player_stamp;
import worker_pool;
import checkout_host;
import binary_copy;
import guest_compiler;
import test_jobs;

fn dev_path_arg(path: const u8[:]) {
    if starts_with(report_system,"windows ") {
        var normalized = str(path);
        for i in normalized.len { if normalized[i] == 92 { normalized[i] = '/'; } }
        push_arg(normalized);
    } else { push_arg(path); }
}

fn dev_start() {
    let raw = host_args();
    if raw.len == 0 { exit(1); }
    if raw.len == 2 && raw[1] == "--source-id" { print(player_version); exit(0); }
    if raw.len == 4 && (raw[1] == "--kernel-worker" || raw[1] == "send-reports") {
        start_player();
        return;
    }
    var dir = resource_dir();
    for i in dir.len { if dir[i] == 92 { dir[i] = '/'; } }
    dev_host.dir.append(dir);
    if raw.len == 3 && raw[1] == "--test-compiled-module" {
        dev_end(if test_compiled_module(raw[2] == "single") { 0 } else { 1 });
        return;
    }
    if raw.len == 6 && raw[1] == "--test-module" {
        for arg in raw { push_arg(arg); }
        return;
    }

    // A project may contain a directory called build or test.
    // Match the CLI's command names before interpreting a path.
    var command: const u8[:] = "-";
    if raw.len >= 2 {
        for spec in CLI_COMMANDS {
            if spec.name == raw[1] { command = raw[1]; break; }
        }
    }
    let sockets = str(dir,NETWORK_DEVICE);
    if file_exists(sockets) { desktop.network_path.append(sockets); }
    if host_env("PEN_DEV_WORK",watchers.owner) {
        for i in watchers.owner.len { if watchers.owner[i] == 92 { watchers.owner[i] = '/'; } }
    }
    var expanded: u8[:][>..] = [];
    var literal = false;
    for word,i in raw {
        let key,_,inline_value = split_once(word,'=');
        var expand = false;
        if word == "--" { literal = true; }
        if i > 0 && !literal && inline_value && starts_with(key,"--") {
            for option in CLI_OPTIONS {
                if option.name == key && option.value.len > 0 && cli_allows(option.commands,command) {
                    expand = true;
                    break;
                }
            }
        }
        if expand { expanded.push(word[..key.len]); expanded.push(word[key.len+1..]); }
        else { expanded.push(word); }
    }
    var argv: const u8[:][>..] = [];
    for value in expanded { argv.push(value); }
    if command == "dev" || command == "web" {
        var checked: u8[>..] = [];
        let status = cli_arguments(expanded,1,checked);
        if status == CLI_INVALID { exit(2); }
        if status != CLI_OK { dev_configure(argv,command); return; }
        dev_session(argv,command == "web");
        return;
    }
    if raw.len >= 2 && raw[1] == "desktop" {
        var run: const u8[:][>..] = [];
        run.push(argv[0]);
        run.push("run");
        var explicit = false;
        for word in argv[2..] {
            if word == "--headless" || word == "--window" { explicit = true; }
            run.push(word);
        }
        if !explicit { run.push("--window"); }
        dev_configure(run,"run");
        return;
    }
    dev_configure(argv,command);
}

fn dev_configure(argv: const u8[:][:], command: const u8[:]) {
    dev_host.command.append(command);
    let playing = command == "run" || command == "-";
    let installed = file_exists(str(dev_host.dir,DEVICE_GPU));
    var explicit = false;
    var gpu = command == "bake-lightmaps" || (installed && (command == "test" || command == "check"));
    var request = false;
    var helper = false;
    var next: const u8[:] = "";
    var literal = false;
    for word,i in argv {
        let path = next == "DIR" || next == "FILE" || next == "PATH" || next == "EXE";
        if i == 0 {
            var executable: u8[>..] = [];
            if !current_program(executable) { exit(1); }
            dev_path_arg(executable);
            continue;
        }
        if literal { push_arg(word); continue; }
        if next.len != 0 {
            if path { dev_path_arg(word); } else { push_arg(word); }
            next = "";
            continue;
        }
        if word == "--" { literal = true; }
        if word == "--help" || word == "-h" || word == "--version" || word == "-V" || word == "--licenses" { helper = true; }
        if word == "--window" || word == "--headless" { explicit = true; }
        if word == "--window" && playing { dev_host.window = true; }
        if word == "--gpu" && (playing || command == "check") { gpu = true; request = true; }
        if word == "--software" && playing { gpu = true; request = true; }
        if word == "--session" && (command == "test-guest" || command == "test-squid") { gpu = installed; }
        if word == "--last" && command == "test" { gpu = false; }
        if word == "--record" && i+1 < argv.len && playing { select_recording(argv[i+1]); }
        if starts_with(word,"-") {
            for option in CLI_OPTIONS {
                if option.name == word && cli_allows(option.commands,command) {
                    next = option.value;
                    break;
                }
            }
            push_arg(word);
        } else if (command == "tool" && i >= 2) || (command == "new" && i > 2) { push_arg(word); }
        else { dev_path_arg(word); }
    }
    if helper { return; }
    guest_matches(argv,command);
    if !explicit && command == "run" && file_exists(str(dev_host.dir,DEVICE)) && interactive_player() {
        dev_host.window = true;
        push_arg("--window");
    }
    if request && !installed {
        write_stderr("build the device with --gpu first\n");
        exit(1);
    }
    dev_host.pending = true;
    desktop.gpu = gpu;
    desktop.audio = !gpu && !dev_host.window && file_exists(str(dev_host.dir,DEVICE)) &&
        (command == "loudness" || recording.dest.len != 0);
    configure_workers(dev_host.window);
}

fn dev_environment(key: const u8[:], out: u8[>..]&) -> bool {
    if key == "PEN_HTTP_PIPE" { out.append("pen:http"); return true; }
    if key == "PEN_LAUNCH_PIPE" || key == "PEN_WINDOW_PIPE" {
        if key == "PEN_LAUNCH_PIPE" && !dev_host.pending { return false; }
        out.push(if key == "PEN_LAUNCH_PIPE" || dev_host.window { '1' } else { '0' });
        return true;
    }
    if key == "PEN_BUTLER_READY" {
        var key_value: u8[>..] = [];
        out.push(if host_env("BUTLER_API_KEY",key_value) && key_value.len > 0 { '1' } else { '0' });
        return true;
    }
    if key == "PEN_CLI_MARK" { out.append(player_version); return true; }
    if key == "PEN_GUEST_OFFER" {
        if !guest_compiler.offer { return false; }
        out.append(desktop.directory);
        return true;
    }
    if key == "PEN_GUEST_AOT" && guest_compiler.offer { return false; }
    if key == "PEN_TEST_PLAN" || key == "PEN_TEST_CPUS" || key == "PEN_TEST_AOT" {
        if dev_host.command[..] != "test-guest" && dev_host.command[..] != "test-squid" { return false; }
        if key == "PEN_TEST_CPUS" { format(out,available_cpus()); return true; }
        if key == "PEN_TEST_AOT" {
            out.push(if automatic_guest(true) && guest_available() { '1' } else { '0' });
            return true;
        }
        if !dev_folder() { return false; }
        if dev_host.tests.len == 0 {
            format(dev_host.tests,dev_host.work,"/tests");
            if !make_dir(dev_host.tests) { return false; }
        }
        out.append(dev_host.tests);
        return true;
    }
    if key == "PEN_SHIP_WORK" || key == "PEN_VISUAL_WORK" {
        if !dev_folder() { return false; }
        out.append(dev_host.work);
        if key == "PEN_VISUAL_WORK" { out.append("/visual"); }
        return true;
    }
    if key == "PEN_PLUGINS" {
        if !host_env(key,out) { format(out,dev_host.dir,"plugins"); }
        for i in out.len { if out[i] == 92 { out[i] = '/'; } }
        return true;
    }
    if key == "XDG_CACHE_HOME" { return dev_cache_home(out); }
    return player_env(key,out);
}

fn dev_ready() -> bool {
    dev_host.pending = false;
    if dev_host.command[..] == "relay" { return local_connect(); }
    if !dev_host.show && !desktop.gpu && !desktop.audio { return true; }
    let device = str(dev_host.dir,if desktop.gpu { DEVICE_GPU } else { DEVICE });
    if dev_host.show && restart_requested(device) { exit(0); }
    let flag = if desktop.audio { "--audio" } else if !dev_host.show { "--headless" } else { "" };
    if !file_exists(device) || !open_device(desktop.process,device,flag) {
        write_stderr(str("cannot start display device ",device,"\n"));
        return false;
    }
    desktop.connected = true;
    return true;
}

fn launch_exchange(data: const u8[:]) -> bool {
    if !contains(data,0 as u8) { write_stdout(data); return true; }
    var c = RequestCursor {};
    let op = field_bytes(data,c);
    if op.len == 0 { return c.ok && c.pos == data.len && dev_ready(); }
    let id = field_int(data,c);
    let ms = field_int(data,c);
    if !c.ok || id == 0 || ms == 0 { return false; }
    if op == "guest" {
        if !guest_compiler.offer || c.pos != data.len { return false; }
        launch_status(0);
        return true;
    }
    if op == "window" {
        dev_host.show = true;
        return c.pos == data.len || (c.pos+1 == data.len && data[c.pos] == 0 && dev_ready());
    }
    if op == "wasm-version" || op == "wasm-opt" || op == "show" || op == "recipe" ||
       op == "cargo" || op == "steamcmd" || op == "butler" { return checkout_run(data,c,op,id); }
    if op == "player-stop" || op == "player-bundle" || op == "player-loose" {
        let target = field_bytes(data,c);
        if !c.ok || c.pos != data.len { return false; }
        launch_status(if play_installation(op,target) { 0 } else { 1 });
        return true;
    }
    if op == "package-copy" {
        let source = field_bytes(data,c);
        let dest = field_bytes(data,c);
        let size = field_int(data,c);
        let marker = field_bytes(data,c);
        if !c.ok || c.pos != data.len || size > 8589934591 { return false; }
        var digest: u8[>..] = [];
        if copy_versioned(source,dest,size,false,marker,digest) { launch_payload(digest); }
        else { launch_status(LAUNCH_TIMEOUT); }
        return true;
    }
    if op == "package-list" || op == "package-block" { return package_bytes(data,c,op=="package-list"); }
    if op == "metadata" || op == "sizes" || op == "snapshot" { return dev_stat(op,data,c); }
    if op == "executable" || op == "installed" || op == "touch" || op == "timestamp" { return dev_apply(op,data,c); }
    return tool_handle(data,c,op,id,ms);
}
fn launch_flush() -> bool {
    if !dev_host.pending || dev_host.request.len == 0 { return true; }
    if dev_host.pos != dev_host.reply.len { return false; }
    dev_host.reply.clear();
    dev_host.pos = 0;
    let ok = launch_exchange(dev_host.request);
    dev_host.request.clear();
    return ok;
}
fn dev_end(status: i64) {
    if dev_host.pending && dev_host.request.len > 0 && !contains(dev_host.request,0 as u8) {
        write_stdout(dev_host.request);
    }
    watchers_finish();
    tools_finish();
    if received.active.len > 0 { retire_players(""); }
    stop_guests();
    var result = status;
    if status == 0 && dev_host.tests.len > 0 && !run_test_plan(dev_host.tests) { result = 1; }
    if dev_host.work.len > 0 {
        var empty: u8[>..] = [];
        let _ = dev_walk(dev_host.work,"remove","",0,empty);
    }
    stop_player(result);
}

// Dev and web share the CLI's actual plugin watchers. Only revision files
// cross the process boundary. Never open a stale build on startup.
struct WatchProcess {
    io: Connection = Connection {},
    active: bool = false,
}
root struct SessionWatchers {
    game: WatchProcess = WatchProcess {},
    tools: WatchProcess = WatchProcess {},
    assets: WatchProcess = WatchProcess {},
    owner: u8[>..] = [],
    next_check: i64 = 0,
}
var watchers = SessionWatchers {};

fn watcher_start(child: WatchProcess&, exe: const u8[:], args: const u8[:][:]) -> bool {
    if !program_spawn(child.io,exe,args,".","",false,true) { return false; }
    child.active = true;
    return true;
}
fn watcher_running(child: WatchProcess&) -> bool {
    if !child.active { return false; }
    if tool_wait(child.io,0) < 0 { return true; }
    program_close(child.io);
    child.active = false;
    return false;
}
fn watcher_stop(child: WatchProcess&) {
    if !child.active { return; }
    if tool_wait(child.io,700) < 0 { tool_kill(child.io); }
    else { program_close(child.io); child.active=false; return; }
    let _ = program_wait(child.io);
    child.active = false;
}
fn watchers_finish() {
    if watchers.game.active || watchers.tools.active || watchers.assets.active {
        let _ = write_file(str(dev_host.work,"/stop"),"");
        watcher_stop(watchers.tools);
        watcher_stop(watchers.assets);
        watcher_stop(watchers.game);
    }
}
fn watcher_check(now: i64) {
    if now < watchers.next_check { return; }
    watchers.next_check = now+100000000;
    if watchers.owner.len != 0 && (file_exists(str(watchers.owner,"/stop")) || !owner_alive()) { dev_end(0); }
    if watchers.game.active && !watcher_running(watchers.game) {
        write_stderr("development compiler stopped\n");
        dev_end(1);
    }
}
fn watchers_start(root: const u8[:], pipeline: bool, project: u8[>..]&) -> bool {
    var exe: u8[>..] = [];
    if !current_program(exe) || !dev_folder() { return false; }
    let game: const u8[:][4] = ["compile","--watch","--project",root];
    let tools: const u8[:][5] = ["compile","--watch","--devtools","--project",root];
    var old: u8[>..] = [];
    let prior = host_env("PEN_DEV_WORK",old);
    if !program_variable("PEN_DEV_WORK",dev_host.work,true) || !owner_set() { return false; }
    let ok = watcher_start(watchers.game,exe,game) && watcher_start(watchers.tools,exe,tools);
    var started = false;
    while ok {
        if project.len == 0 { let _ = read_file(str(dev_host.work,"/project"),project); }
        if project.len > 0 && !started {
            started = true;
            if pipeline && file_exists(str(project,"/pipeline.json")) {
                let jobs: const u8[:][4] = ["assets","--watch","--project",project[..]];
                if !watcher_start(watchers.assets,exe,jobs) { return false; }
            }
        }
        if !watcher_running(watchers.game) { break; }
        if started && file_exists(str(dev_host.work,"/build")) &&
           (!watcher_running(watchers.tools) || file_exists(str(dev_host.work,"/tools"))) {
            let _ = program_variable("PEN_DEV_WORK",old,prior);
            owner_clear();
            return true;
        }
        sleep_ms(50);
    }
    return false;
}

fn dev_session(argv: const u8[:][:], web: bool) {
    var game = str(".");
    var play: const u8[:][>..] = [];
    var headless = false;
    var pipeline = true;
    var i: i64 = 2;
    while i < argv.len {
        let word = argv[i];
        i += 1;
        if word == "--project" {
            if i == argv.len || argv[i].len == 0 { write_stderr("missing --project directory\n"); exit(2); }
            game.clear(); game.append(argv[i]); i += 1;
        } else if word == "--headless" { headless = true; }
        else if word == "--no-pipeline" { pipeline = false; }
        else {
            play.push(word);
            for opt in CLI_OPTIONS {
                if opt.name == word && opt.value.len > 0 && i < argv.len {
                    play.push(argv[i]);
                    i += 1;
                    break;
                }
            }
        }
    }
    var project: u8[>..] = [];
    if web && desktop.network_path.len == 0 {
        write_stderr("build the development server with --network\n");
        exit(1);
    }
    if !watchers_start(game,pipeline,project) {
        write_stderr("cannot start development watchers\n");
        dev_end(1);
    }
    var command: const u8[:][>..] = [];
    command.push(argv[0]);
    if web {
        command.push("--web-host");
        command.push(project[..]);
        command.push(dev_host.work[..]);
    } else {
        command.push("run");
        command.push("--game");
        command.push(project[..]);
        command.push("--dev-session");
        command.push(dev_host.work[..]);
        command.push(if headless { "--headless" } else { "--window" });
    }
    command.append(play);
    dev_configure(command,if web { "--web-host" } else { "run" });
}

fn developer_write(path: const u8[:], data: const u8[:]) -> bool {
    if path == "pen:http" { return !dev_host.pending && data == "open" && local_connect(); }
    if desktop.directory.len > 0 && starts_with(path,desktop.directory) {
        for i in desktop.guest.len {
            if path == str(desktop.directory,"/",i+1,"/requests") && !desktop.guest[i].running {
                return guest_request(i,data);
            }
        }
    }
    return player_write(path,data);
}

fn local_connect() -> bool {
    if desktop.network_path.len == 0 { write_stderr("build the socket device with --network\n"); return false; }
    if desktop.connected {
        desktop.connected = false;
        if close_device(desktop.process) != 0 { return false; }
        desktop.process = Connection {};
    }
    desktop.active = -1;
    desktop.connected = open_device(desktop.process,desktop.network_path,"");
    return desktop.connected;
}
