// The command line side of live sessions and readable scenes.
import std;
import os;
import json;
import text_util;
import checkout;
import live;
import saves;
import scene_text;

fn live_usage() {
    print("pen live [--project DIR] [--timeout SECONDS] [STEP...]");
    print("  Plays script steps in the game that `pen dev` is running in this checkout");
    print("  and prints a JSON answer. Without steps it reports the current frame.");
    print("  pause, resume, step=N, rewind=N        Control time");
    print("  shot=NAME                              Save the picture");
    print("  point=X,Y[,NAME]                       Save the surroundings of a point");
    print("  region=X,Y,W,H[,NAME]                  Save an area");
    print("  film=NAME[,EVERY] ... cut              Save every Nth frame and one sheet of them");
    print("  key=K down=K up=K click=X,Y move=X,Y   Play the game, with wait=FRAMES in between");
    print("  game=EVENT[,V...] tune=NAME=VALUE      Send a declared event or set a tunable");
    print("  console=CODE[,V] overlay=/COMMAND[,V]  Run a game or developer console command");
    print("  ask=OPERATION[,V...][,TEXT]            Ask the developer service (frame, memory, log...)");
    print("  built                                  Wait for the last edit to compile and load");
    print("  mark                                   Wait until the player marks something with F4");
    print("  scene                                  Write the scene as it is now to src/main.scene");
    print("  Coordinates use a page 960 wide, whatever the window's size.");
}

fn live_command() -> i64 {
    var from: u8[>..] = [];
    var steps: u8[>..] = [];
    var seconds: i64 = 600;
    var i: i64 = 2;
    while i < arg_count() {
        var word: u8[>..] = [];
        arg(i,word);
        i += 1;
        if word[..] == "--project" || word[..] == "--timeout" {
            var value: u8[>..] = [];
            if i < arg_count() { arg(i,value); i += 1; }
            if word[..] == "--project" { from.append(value); continue; }
            let n,ok = parse_int(value);
            if !ok || n < 1 { write_stderr("--timeout takes a number of seconds\n"); return 2; }
            seconds = n;
            continue;
        }
        if contains(word,'\n') { write_stderr("a step cannot contain a line break\n"); return 2; }
        // One argument can hold several steps, unless the step carries text.
        let key,_,_ = split_once(word,'=');
        if key == "type" || key == "ask" || key == "compose" || key == "commit" || key == "overlay" {
            steps.append(word);
        } else {
            for c in word { steps.push(if c == ' ' || c == '\t' { '\n' } else { c }); }
        }
        steps.push('\n');
    }
    var root: u8[>..] = [];
    if !find_checkout(from,root) { write_stderr("error: cannot find pen.json, pass --project DIR\n"); return 1; }
    let dir = str(root,"/.pen/live");
    if !file_exists(str(dir,"/session")) {
        write_stderr("error: no game is running here, start one with `pen dev`\n"); return 1;
    }
    let id = str(time_ns());
    let request = str(dir,"/",id,LIVE_REQUEST);
    let answer = str(dir,"/",id,".json");
    if !write_file_atomic(request,steps) { write_stderr("error: could not write the request\n"); return 1; }
    let sent = clock_ns();
    var out: u8[>..] = [];
    while !file_exists(answer) {
        let waited = (clock_ns()-sent)/1000000000;
        if !file_exists(str(dir,"/session")) {
            let _ = delete_file(request);
            write_stderr("error: the game closed before it answered\n"); return 1;
        }
        if waited >= seconds {
            if !delete_file(request) { let _ = write_file(str(dir,"/",id,".cancel"),""); }
            write_stderr("error: the game did not answer in time\n"); return 1;
        }
        sleep_ms(5);
    }
    if !read_file(answer,out) { write_stderr("error: could not read the answer\n"); return 1; }
    let _ = delete_file(answer);
    write_stdout(out);
    return if starts_with(out,"{\"ok\":true") { 0 } else { 1 };
}

fn scene_usage() {
    print("pen scene [DIR] [--check]");
    print("  Without src/main.scene.json, write it from src/main.scene. With it, write");
    print("  src/main.scene from the text. --check only reports whether they agree.");
    print("  src/assets/scene.json describes a scene that is not in Ink's own format.");
}

// Convert between src/main.scene and src/main.scene.json without a game.
fn scene_command() -> i64 {
    var from: u8[>..] = [];
    var check = false;
    for i in 2..arg_count() {
        var word: u8[>..] = [];
        arg(i,word);
        if word[..] == "--check" { check = true; }
        else if word[..] != "--project" { from.clear(); from.append(word); }
    }
    var root: u8[>..] = [];
    if !find_checkout(from,root) { write_stderr("error: cannot find pen.json, pass --project DIR\n"); return 1; }
    let scene = str(root,"/src/main.scene");
    var raw: u8[>..] = [];
    var lanes: f32[>..] = [];
    var why: u8[>..] = [];
    var loaded = read_file(scene,raw);
    var schema: i64 = 0;
    if loaded { let found,ok = decode_save_file(raw,lanes,why); schema = found; loaded = ok; }
    if !loaded {
        write_stderr(str("error: cannot read ",scene,". Save the scene in the game once\n")); return 1;
    }
    var t = SceneText {};
    let path = str(root,"/src/main.scene.json");
    let described = file_exists(path);
    if !scene_text_open(t,str(root,"/src/assets"),path,true) { write_stderr(str("error: ",t.error,"\n")); return 1; }
    if !described {
        if check { write_stderr(str("error: ",path," does not exist\n")); return 1; }
        if !scene_text_write(t,lanes) { write_stderr(str("error: ",t.error,"\n")); return 1; }
        print(path);
        return 0;
    }
    var text: f32[>..] = [];
    if !read_file(path,t.seen) || !scene_text_parse(t.description,t.seen,text,t.error) {
        write_stderr(str("error: ",path,": ",t.error,"\n")); return 1;
    }
    if text[..] == lanes[..] { print("the scene and its text agree"); return 0; }
    if check { write_stderr("error: src/main.scene differs from src/main.scene.json, run pen scene\n"); return 1; }
    var bytes: u8[>..] = [];
    encode_save_file(schema,text,bytes);
    if !write_file_atomic(scene,bytes) { write_stderr(str("error: cannot write ",scene,"\n")); return 1; }
    print(scene);
    return 0;
}
