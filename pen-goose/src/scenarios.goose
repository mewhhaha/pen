// A scenario is a separate, suspended Wasm call. Each callback finishes
// before the test guest resumes. Pen owns the files and the game session.
import std;
import os;
import json;
import binary;
import assets;
import commands;
import edits;
import guest;
import package;
import packets;
import picture;
import plugins;
import png;
import protocol;
import reload;
import render;
import scenario_io;
import scenario_ui;
import sha256;
import text_util;
import wasm_dec;
import wasm_vm;
import window_wire;
import gpu_scene;
import aot_client;

fn scenario_picture(s: Scenario&, fb: const Framebuffer&) -> bool {
    let path = str(s.out,"/",s.text);
    var png: u8[>..] = [];
    if !png_encode_rgba(fb.width,fb.height,fb.rgba,png) || !write_file(str(path,".png"),png) {
        return scenario_error(s,"cannot write screenshot");
    }
    if !s.do_compare { return true; }
    let reference = str(s.golden,"/",s.text,".png");
    if s.update {
        if !ensure_directory(s.golden) || !write_file_atomic(reference,png) {
            return scenario_error(s,"cannot update golden image");
        }
        s.trace.append(",\"golden_updated\":");
        json::format_string(s.trace,reference);
    } else {
        var expected: u8[>..] = [];
        if !read_file(reference,expected) {
            format(s.error,"missing golden ",reference,", use --update to create it");
            return false;
        }
        if !write_file(str(path,".golden.png"),expected) { return scenario_error(s,"cannot copy golden image"); }
        let diff,ok = compare_picture(fb.width,fb.height,fb.rgba,expected,str(path,".diff.png"));
        if !ok { return scenario_error(s,"screenshot comparison failed"); }
        format(s.trace,",\"rmse\":",diff.rmse);
        if diff.rmse > s.tolerance {
            format(s.error,"screenshot ",s.text,": RMSE ",diff.rmse," exceeds ",s.tolerance);
            return false;
        }
    }
    s.assertions += 1;
    return true;
}

fn scenario_snapshot(s: Scenario&, game: LiveGame&, result: f32[>..]&) -> bool {
    var state: f32[>..] = [];
    if !session_state_lanes(game,OP_SNAPSHOT,state) { return scenario_error(s,"cannot get game snapshot"); }
    result.push(game.sess.schema as f32);
    result.append(state);
    return true;
}

fn scenario_save(s: Scenario&, game: LiveGame&, packet: const f32[:], layout: const PacketLayout&,
                 fb: const Framebuffer&) {
    if s.saved { return; }
    s.saved = true;
    if s.error.len > 0 && !save_fb_png(fb,str(s.out,"/failure.png")) {
        scenario_artifact_error(s,"could not save failure screenshot");
    }
    var state: f32[>..] = [];
    var save: u8[>..] = [];
    if session_state_lanes(game,OP_SNAPSHOT,state) {
        encode_save_file(game.sess.schema,state,save);
        if !write_file(str(s.out,"/state.bin"),save) { scenario_artifact_error(s,"cannot write state.bin"); }
    } else { scenario_artifact_error(s,"game snapshot failed"); }
    var tree: u8[>..] = [];
    scenario_ui(packet,layout,tree);
    if !write_file(str(s.out,"/ui.json"),tree) { scenario_artifact_error(s,"cannot write ui.json"); }
}

fn scenario_dispatch(s: Scenario&, game: LiveGame&, events: EventRecord[>..]&,
                     packet: const f32[:], layout: const PacketLayout&, fb: const Framebuffer&,
                     pictured: bool, result: f32[>..]&) -> i64 {
    if s.op == TEST_DRIVER_OP_STEP {
        if s.ticks < s.stop_at { return DRIVE_TICK; }
    } else if s.op == TEST_DRIVER_OP_CLICK || s.op == TEST_DRIVER_OP_VISIBLE || s.op == TEST_DRIVER_OP_HIDDEN {
        return scenario_locate(s,packet,layout,events);
    } else if s.op == TEST_DRIVER_OP_PRESS {
        if s.phase < 2 {
            events.push(ev_make(if s.phase == 0 { EV_KEY_DOWN } else { EV_KEY_UP },s.key,0.0,0.0,0.0));
            s.phase += 1;
            return DRIVE_TICK;
        }
    } else if s.op == TEST_DRIVER_OP_SNAPSHOT {
        if !scenario_snapshot(s,game,result) { return DRIVE_STOP; }
    } else if s.op == TEST_DRIVER_OP_SCREENSHOT {
        if !pictured { return DRIVE_PICTURE; }
        if !scenario_picture(s,fb) { return DRIVE_STOP; }
    } else if s.op == TEST_DRIVER_OP_FINISH {
        if s.assertions == 0 {
            s.error.append("session test made no assertions");
            return DRIVE_STOP;
        }
        s.finished = true;
        result.push(s.assertions as f32);
        result.push(0.0);
    }
    return SCENARIO_REPLY;
}

fn driver_reply(s: Scenario&, handle: PenSession&, code: const WasmModule&, vm: WasmVm&,
                result: const f32[:]) -> bool {
    let ptr,ok = guest_write_f32_array(vm,code,handle.alloc_func,result,handle.err);
    if !ok { return scenario_error(s,handle.err); }
    vm_push(vm,ptr);
    let status = vm_run(vm,code,0);
    if status == VM_YIELD_HOST {
        if !session_extract_yield_packet(handle,vm,handle.raw_resp) { return scenario_error(s,handle.err); }
        return scenario_begin(s,handle.raw_resp,"");
    }
    if status != VM_DONE {
        format(s.error,"session driver trapped: ",vm.trap_msg);
        return false;
    }
    if !s.finished { return scenario_error(s,"session test must finish through pen/test.run"); }
    if vm.sp < 1 { return scenario_error(s,"session driver returned no report"); }
    let report = u32v(vm.stack[vm.sp-1]) as i64;
    if report < 4 || !test_report(vm.mem,report,VTYPE_ARRAY_F32,s.error) {
        return scenario_error(s,"invalid session test report");
    }
    if !vm_hook(vm,code,handle.finish_func,0) || !vm_hook(vm,code,handle.reset_func,0) {
        return scenario_error(s,"scenario cleanup failed");
    }
    s.returned = true;
    return true;
}

// The suspension point is before the next game tick. Queries and pictures
// can use the current frame repeatedly without running the simulation again.
fn scenario_poll(s: Scenario&, handle: PenSession&, code: const WasmModule&, vm: WasmVm&, game: LiveGame&,
                 events: EventRecord[>..]&, packet: const f32[:], layout: const PacketLayout&,
                 fb: const Framebuffer&, pictured: bool, tick: i64) -> i64 {
    s.ticks = tick;
    while s.error.len == 0 && !s.returned && scenario_deadline(s) {
        var reply: f32[>..] = [];
        let action = scenario_dispatch(s,game,events,packet,layout,fb,pictured,reply);
        if action == DRIVE_TICK || action == DRIVE_PICTURE { return action; }
        if !scenario_deadline(s) { break; }
        scenario_end(s);
        if action != SCENARIO_REPLY || !driver_reply(s,handle,code,vm,reply) { break; }
    }
    scenario_end(s);
    if s.error.len > 0 && !pictured { return DRIVE_PICTURE; }
    scenario_save(s,game,packet,layout,fb);
    return DRIVE_STOP;
}

fn execute_scenario<Display>(s: Scenario&, opts: RunOpts&, code: const WasmModule&, index: i64) -> bool {
    var vm = WasmVm {};
    var handle = PenSession {};
    handle.main_func = index;
    handle.abi_kind = ABI_SQUID;
    handle.alloc_func = mod_find_export(code,"squid:allocate",0);
    handle.reset_func = mod_find_export(code,"squid:reset",0);
    handle.finish_func = mod_find_export(code,"squid:finish_invocation",0);
    if handle.alloc_func < 0 { return scenario_error(s,"missing driver allocator"); }
    vm.deadline_ns = s.deadline;
    vm.next_poll = 1;
    if !open_interpreter(handle,code,vm) { return scenario_error(s,handle.err); }
    if !scenario_begin(s,handle.raw_resp,opts.game_dir) { return false; }
    opts.width = s.width;
    opts.height = s.height;
    opts.frames = 2147483647;
    opts.deadline_ns = s.deadline;
    path_join(s.out,"data",opts.data_dir);
    path_join(s.out,"input.penrec",opts.record_file);
    let status = drive_session<Display>(opts,true) { game,events,packet,layout,fb,pictured,tick,ended =>
        if ended { let _ = scenario_error(s,"the game exited before the scenario finished"); }
        scenario_poll(s,handle,code,vm,game,events,packet,layout,fb,pictured,tick)
    };
    if status != 0 { return scenario_error(s,"game session failed"); }
    if !s.returned { return scenario_error(s,"the game exited before the scenario finished"); }
    return true;
}

fn run_scenario(code: const WasmModule&, name: const u8[:], directory: const u8[:], golden: const u8[:],
                bundle: const u8[:], gpu: bool, update: bool) -> bool {
    if !safe_scenario_name(name) { return plugin_error("invalid session test name"); }
    let index = mod_find_export(code,name,0);
    if index < 0 || index >= code.funcs.len || code.funcs[index].is_import {
        return plugin_error("missing session test export");
    }
    let sig = code.types[code.funcs[index].type_idx];
    if sig.param_len != 1 || code.type_pool[sig.param_start] != VT_EXTERNREF ||
        sig.res_len != 1 || code.type_pool[sig.res_start] != VT_I32 {
        return plugin_error("invalid session driver Wasm signature");
    }
    var s = Scenario {};
    path_join(directory,name,s.out);
    path_join(golden,name,s.golden);
    if !ensure_directory(s.out) { return plugin_error("cannot create scenario output"); }
    s.update = update;
    s.deadline = clock_ns()+tests_request.timeout*1000000000;
    var opts = RunOpts {};
    opts.game_dir.append(bundle);
    opts.gpu = gpu;
    opts.aot = tests_request.aot;
    let ran = execute_scenario(s,opts,code,index) { kind,events,rgba,catalog,packet,layout,assets,graphics,renderer,store,retained =>
        kind != WINDOW_GPU || gpu_present(graphics,renderer,assets,store,packet,layout,retained,s.width,s.height,rgba)
    };
    let written = scenario_report(s);
    if !ran || !written {
        write_stderr(str("FAIL ",name," (",s.error,")\nsession artifacts: ",s.out,"\n"));
        return false;
    }
    write_stderr(str("PASS ",name," (",s.ticks," ticks, ",s.assertions," assertions)\n"));
    return true;
}

fn scenario_module(module: ScenarioModule, number: i64, root: const u8[:], out: const u8[:],
                   golden: const u8[:], bundle: const u8[:], gpu: bool, update: bool) -> i64,i64 {
    let path = tests_request.labels[module.path.start..module.path.start+module.path.len];
    let prefix = tests_request.labels[module.prefix.start..module.prefix.start+module.prefix.len];
    let rel = if within_root(path,root) && path.len > root.len { path[root.len+1..] } else { path };
    var key: u8[>..] = [];
    for c in path_stem(rel) {
        if (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' { key.push(c); }
        else { key.push('-'); }
    }
    var hash: u8[>..] = [];
    let digest = sha256_bytes(rel);
    append_sha256_hex(hash,digest);
    key.push('-'); key.append(hash[..8]);
    var code = WasmModule {};
    var bytes: u8[>..] = [];
    if !read_file(str(tests_request.directory,"/driver-",number,".wasm"),bytes) ||
       !decode_wasm_module(bytes,code) || code.abi_version != 8 || !game_exchange_import(code) {
        write_stderr(str("invalid session driver ",rel," ",code.err,"\n"));
        return 0,1;
    }
    var passed: i64 = 0;
    var failed: i64 = 0;
    for func in code.signatures {
        let name = mod_str(code,func.name);
        if !starts_with(name,prefix) || (tests_request.filter.len > 0 && find(name,tests_request.filter) < 0) { continue; }
        if func.parameter != VTYPE_CALLBACK || func.callback_in != VTYPE_ARRAY_F32 ||
           func.callback_out != VTYPE_ARRAY_F32 || func.result != VTYPE_ARRAY_F32 {
            write_stderr(str("FAIL ",name," (expected Array F32 driver and report)\n"));
            failed += 1;
            continue;
        }
        if run_scenario(code,name,str(out,"/",key),str(golden,"/",key),bundle,gpu,update) { passed += 1; }
        else { failed += 1; }
    }
    if passed+failed == 0 && tests_request.filter.len == 0 {
        write_stderr(str("no session tests in ",rel,"\n"));
        return 0,1;
    }
    return passed,failed;
}

fn session_tests(root: const u8[:], output: const u8[:], update: bool) -> i64 {
    var pipe: u8[>..] = [];
    let gpu = env("PEN_GPU_PIPE",pipe) && pipe[..] == "1";
    var flag: u8[>..] = [];
    if !gpu && !tests_request.software && !(env("PEN_SOFTWARE",flag) && flag[..] == "1") {
        write_stderr("build the device with just pen-goose --gpu or select --software\n");
        return 1;
    }
    if !run_plugin(root,"","",false,true) { return 1; }
    let base = if output.len > 0 { str(output) } else { str(root,"/.pen/session-tests") };
    let golden = if tests_request.golden.len > 0 { str(tests_request.golden) } else { str(root,"/tests/scenarios/golden") };
    let out = str(base,"/run-",random_seed(),"-",time_ns());
    if is_dir(out) || !ensure_directory(out) { write_stderr("cannot create session output directory\n"); return 1; }
    var bundle = Package {loose: true};
    path_join(out,"game",bundle.folder);
    if !write_bundle(bundle,root,false,false,false,false,true,str(tests_request.directory,"/game.wasm"),
                     str(root,"/src/assets"),str(root,"/src/main.scene")) { return 1; }
    write_stderr(str("session artifacts: ",out,"\n"));
    finish_compilation();
    var passed: i64 = 0;
    var failed: i64 = 0;
    for module,i in tests_request.scenarios {
        let p,f = scenario_module(module,i,root,out,golden,bundle.folder,gpu,update);
        passed += p;
        failed += f;
    }
    if gpu {
        send_word(0);
        var ack: u8[>..] = [];
        if !read_exact(ack,4) || binary::u32le(ack,0) != 0 { return 1; }
    }
    write_stderr(str("guest tests: ",passed," passed, ",failed," failed\n"));
    return if failed == 0 { 0 } else { 1 };
}
