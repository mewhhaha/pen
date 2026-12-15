// Bind the session and discovery methods from wit/pen-plugin.wit. Intern
// expected types in the instance's own linker so only the resource ID is
// plugin-specific. Function signatures include all nested record labels.
import std;
import os;
import plugin_component;
import plugin_process;
import plugin_child;
import runtime.store;
import runtime.budget;
import component.linker;
import component.instance;
import component.resource;
import component.canonical;
import component.indirect;
import component.error;

fn graph_program(inst: wcomp::ComponentInstance&, ty: i64, settings: const u8[:]) -> wcomp::ComponentVal {
    let fields = [generator_input(inst,compiler.root_dir),generator_input(inst,compiler.entry),generator_input(inst,settings)];
    let start = inst.children.len;
    inst.children.append(fields);
    return wcomp::ComponentVal {ty:ty,first:start,length:3,..};
}

fn graph_ok(inst: const wcomp::ComponentInstance&, result: wcomp::ComponentVal) -> bool {
    if result.bits == 0 { return true; }
    return plugin_error(wcomp::byte_contents(inst,inst.children[result.first]));
}

// Function parameter labels are diagnostic metadata in wtime. Use the
// linker's compatibility rule, preserving nested record and variant names,
// resource identity and the distinction between sync and async functions.
fn graph_method(l: wcomp::ComponentLinker&, id: i64, params: const i64[:], result: i64) -> bool {
    let expected = wcomp::function_type(l,params,result);
    return wcomp::compatible_signature(l,l.funcs[id].signature,expected);
}

fn graph_open(engine: wrt::Engine&, store: wrt::Store&, inst: wcomp::ComponentInstance&,
              graph: const PluginGraph&, rt: PluginRuntime&, settings: const u8[:]) -> bool {
    let open = graph_export(graph,inst,rt,"[static]session.open");
    rt.build_id = graph_export(graph,inst,rt,"[method]session.build");
    rt.close_id = graph_export(graph,inst,rt,"[method]session.close");
    rt.watch_id = graph_export(graph,inst,rt,"[method]session.watched");
    if open < 0 || rt.build_id < 0 || rt.close_id < 0 || rt.watch_id < 0 { return plugin_error("missing compiler method"); }
    let l = &inst.bindings;
    let signature = l.funcs[open].signature;
    let result = l.types[signature-128].result;
    let own = output_field(l,result,0x6a,2,0,"");
    if own < 128 || l.types[own-128].tag != 0x69 { return plugin_error("expected compiler session resource"); }
    let borrow = wcomp::handle_type(l,l.types[own-128].resource,false);
    let rec = plugin_records(l);
    let none: const u8[:][0] = [];
    let bytes = graph_type(l,0x70,[wcomp::U8],none);
    let problems = graph_type(l,0x70,[rec.diagnostic],none);
    let variant = graph_type(l,0x71,[bytes,problems],["built","rejected"]);
    let built = graph_type(l,0x6a,[variant,wcomp::STRING],none);
    let closed = graph_type(l,0x6a,[0,wcomp::STRING],none);
    if output_field(l,result,0x6a,2,1,"") != wcomp::STRING ||
       !graph_method(l,open,[rec.program],result) ||
       !graph_method(l,rt.build_id,[borrow,rec.overlays],built) ||
       !graph_method(l,rt.watch_id,[borrow],rec.paths) ||
       !graph_method(l,rt.close_id,[borrow],closed) {
        return plugin_error("invalid compiler signature");
    }
    rt.overlays = rec.overlays;
    rt.overlay = rec.overlay;
    rt.optional = rec.optional;
    var opened = wcomp::ComponentVal {};
    let program = graph_program(inst,rec.program,settings);
    if !graph_invoke(engine,store,inst,graph,rt,open,[program],opened) || !graph_ok(inst,opened) { return false; }
    rt.session = inst.children[opened.first];
    return true;
}

fn graph_close(engine: wrt::Engine&, store: wrt::Store&, inst: wcomp::ComponentInstance&,
               graph: const PluginGraph&, rt: PluginRuntime&) -> bool {
    graph_begin(inst.bytes,inst.children,rt);
    var result = wcomp::ComponentVal {};
    if !graph_invoke(engine,store,inst,graph,rt,rt.close_id,[rt.session],result) { return false; }
    let ok = graph_ok(inst,result);
    let resource = inst.bindings.types[rt.session.ty-128].resource;
    let h = wcomp::ResourceHandle {type_id:resource,table_id:rt.session.bits as u32,owned:true,..};
    let dropped = wcomp::drop_resource(engine,store,inst,h) { event, params, out =>
        graph_host(graph,store,inst,rt.deadline,event,params,out)
    };
    if dropped.kind != wcomp::ComponentErrorKind.None { return plugin_error(str("[dtor]session trapped: ",dropped.message)); }
    return ok;
}

fn graph_find_type(l: wcomp::ComponentLinker&, records: PluginRecords) -> i64 {
    let s = wcomp::STRING;
    let none: const u8[:][0] = [];
    let expect = graph_type(l,0x71,[0,0,s],["checks","traps","rejected"]);
    let module = graph_type(l,0x72,[s,s,records.overlays,s,expect],["path","entry","overlays","prefix","expect"]);
    let modules = graph_type(l,0x70,[module],none);
    let result = graph_type(l,0x6a,[modules,s],none);
    return wcomp::function_type(l,[records.program,records.paths,records.optional],result);
}

fn graph_string(inst: const wcomp::ComponentInstance&, record: wcomp::ComponentVal, index: i64) -> const u8[:] {
    return wcomp::byte_contents(inst,inst.children[record.first+index]);
}

fn graph_optional(inst: const wcomp::ComponentInstance&, record: wcomp::ComponentVal, index: i64) -> const u8[:] {
    let opt = inst.children[record.first+index];
    return if opt.bits == 0 { "" } else { graph_string(inst,opt,0) };
}
