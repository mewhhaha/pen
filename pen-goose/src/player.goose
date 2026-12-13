// Shipping entry point. The package contains only the player and game data.
import std;
import os;
import commands;
import options;

fn main() {
    var opts = RunOpts {};
    opts.game_dir.append("game");
    var i: i64 = 1;
    var size_set = false;
    while i < arg_count() {
        var flag: u8[>..] = [];
        arg(i,flag);
        if flag[..] == "--headless" { i += 1; continue; }
        if flag[..] == "--help" {
            print("Usage: ./pen --allow-files . -- [--frames N] [--size WxH] [--shot FILE] [--script STEPS] [--data DIR] [--record-input FILE | --replay FILE]");
            return;
        }
        let consumed = run_option(opts,flag,i,size_set);
        if consumed == 0 { write_stderr(str("unknown player option: ",flag,"\n")); }
        if consumed <= 0 { exit(2); }
        i += consumed;
    }
    exit(cmd_run(opts));
}
