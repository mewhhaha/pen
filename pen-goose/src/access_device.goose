// Optional Linux accessibility device. Only UI snapshots and requested
// actions cross this process boundary. The guest owns every state change.
import std;
import os;
import binary;
import dbus;
import packets;
import access_model;

const AT_ROOT = "/org/a11y/atspi/accessible/root";
const AT_REGISTRY = "org.a11y.atspi.Registry";
const AT_ACCESS = "org.a11y.atspi.Accessible";
const AT_APP = "org.a11y.atspi.Application";
const AT_COMPONENT = "org.a11y.atspi.Component";
const AT_ACTION = "org.a11y.atspi.Action";
const AT_VALUE = "org.a11y.atspi.Value";
const AT_PROPERTIES = "org.freedesktop.DBus.Properties";

root struct Adapter {
    conn: u64,
    name: u8[>..] = [],
    app_id: u64 = 0,
    sent: i64 = 0,
}

fn object_path(key: i64) -> u8[>..] {
    if key == 0 { return str(AT_ROOT); }
    return str("/org/a11y/atspi/accessible/n",key);
}

fn object_index(tree: const AccessTree&,path: const u8[:]) -> i64 {
    if path == AT_ROOT { return 0; }
    let prefix = "/org/a11y/atspi/accessible/n";
    if path.len <= prefix.len || path.len > prefix.len+8 || path[..prefix.len] != prefix { return -1; }
    var key: i64 = 0;
    for c in path[prefix.len..] {
        if c < '0' || c > '9' { return -1; }
        key = 10*key+(c as i64)-48;
    }
    return access_index(tree,key);
}

fn reference(out: BusIter&,a: const Adapter&,tree: const AccessTree&,i: i64) {
    if i < 0 { bus_object(out,"","/org/a11y/atspi/null"); }
    else { bus_object(out,a.name,object_path(tree.items[i].key)); }
}

fn action_at(n: AccessItem,index: i64) -> i64 {
    // Component.GrabFocus and Value.CurrentValue have their own interfaces.
    var pos: i64 = 0;
    for k in UI_ACTION_COUNT {
        if k == UI_ACTION_FOCUS || k == UI_ACTION_SET_VALUE || (n.actions & (1<<k)) == 0 { continue; }
        if pos == index { return k; }
        pos += 1;
    }
    if index < 0 { return pos; }
    return -1;
}

fn action_name(action: i64) -> const u8[:] {
    if action == UI_ACTION_ACTIVATE { return "click"; }
    if action == UI_ACTION_INCREMENT { return "increment"; }
    if action == UI_ACTION_DECREMENT { return "decrement"; }
    if action == UI_ACTION_EXPAND { return "expand"; }
    if action == UI_ACTION_COLLAPSE { return "collapse"; }
    if action == UI_ACTION_BLUR { return "blur"; }
    return "";
}

fn perform(a: Adapter&,n: AccessItem,action: i64,value: f64) -> bool {
    if action < 0 || action >= UI_ACTION_COUNT || (n.actions & (1<<action)) == 0 { return false; }
    if !(value >= -3.40282346e38 && value <= 3.40282346e38) { return false; }
    var data: u8[>..] = [];
    binary::write_u32le(data,n.key as u32);
    binary::write_u32le(data,action as u32);
    binary::write_f32le(data,value as f32);
    if !write_file_atomic(str("action-",a.sent),data) { return false; }
    a.sent += 1;
    return true;
}

fn variant_string(out: BusIter&,value: const u8[:]) {
    var v = BusIter {};
    bus_begin(out,'v',"s",v);
    bus_string(v,'s',value);
    bus_end(out,v);
}

fn variant_int(out: BusIter&,value: u64) {
    var v = BusIter {};
    bus_begin(out,'v',"i",v);
    bus_write(v,'i',value);
    bus_end(out,v);
}

fn variant_double(out: BusIter&,value: f64) {
    var v = BusIter {};
    bus_begin(out,'v',"d",v);
    bus_write(v,'d',binary::bits_of_f64(value));
    bus_end(out,v);
}

fn property(a: const Adapter&,tree: const AccessTree&,n: AccessItem,iface: const u8[:],field: const u8[:],out: BusIter&) -> bool {
    if iface == AT_ACCESS {
        if field == "Name" { variant_string(out,access_text(tree,n.name)); }
        else if field == "Description" { variant_string(out,access_text(tree,n.description)); }
        else if field == "ChildCount" { variant_int(out,n.count as u64); }
        else if field == "Locale" { variant_string(out,""); }
        else if field == "AccessibleId" { variant_string(out,str(n.key)); }
        else if field == "Parent" {
            var v = BusIter {};
            bus_begin(out,'v',"(so)",v);
            if n.parent < 0 { bus_object(v,AT_REGISTRY,AT_ROOT); }
            else { reference(v,a,tree,n.parent); }
            bus_end(out,v);
        } else { return false; }
    } else if iface == AT_APP && n.key == 0 {
        if field == "ToolkitName" { variant_string(out,"Pen"); }
        else if field == "Version" { variant_string(out,"2"); }
        else if field == "AtspiVersion" { variant_string(out,"2.1"); }
        else if field == "Id" { variant_int(out,a.app_id); }
        else { return false; }
    } else if iface == AT_ACTION && field == "NActions" { variant_int(out,action_at(n,-1) as u64); }
    else if iface == AT_VALUE && n.numeric {
        if field == "Text" { variant_string(out,access_text(tree,n.text)); }
        else if field == "CurrentValue" { variant_double(out,n.value); }
        else if field == "MinimumValue" { variant_double(out,n.minimum); }
        else if field == "MaximumValue" { variant_double(out,n.maximum); }
        else if field == "MinimumIncrement" { variant_double(out,n.step); }
        else { return false; }
    } else { return false; }
    return true;
}

fn interfaces(out: BusIter&,n: AccessItem) {
    var child = BusIter {};
    bus_begin(out,'a',"s",child);
    bus_string(child,'s',AT_ACCESS);
    bus_string(child,'s',if n.key == 0 { AT_APP } else { AT_COMPONENT });
    if action_at(n,-1) > 0 { bus_string(child,'s',AT_ACTION); }
    if n.numeric { bus_string(child,'s',AT_VALUE); }
    bus_end(out,child);
}

fn states(out: BusIter&,n: AccessItem) {
    var child = BusIter {};
    bus_begin(out,'a',"u",child);
    bus_write(child,'u',n.states & 0xffffffff);
    bus_write(child,'u',n.states>>32);
    bus_end(out,child);
}

fn role_name(role: i64) -> const u8[:] {
    if role == 23 { return "frame"; }
    if role == 75 { return "application"; }
    if role == 98 { return "list box"; }
    for r,i in ACCESS_ROLES {
        if r == role {
            let names: const u8[:][UI_ROLE_COUNT] = [
                "grouping","label","heading","button","check box","toggle button","slider","spin button",
                "list","list item","dialog","menu","menu item","page tab list","page tab","panel","tool bar",
                "image","status bar","progress bar","grouping","radio button","entry","log",
            ];
            return names[i];
        }
    }
    return "unknown";
}

fn accessible(a: const Adapter&,tree: const AccessTree&,n: AccessItem,method: const u8[:],args: BusIter&,out: BusIter&) -> bool {
    var child = BusIter {};
    if method == "GetInterfaces" { interfaces(out,n); }
    else if method == "GetRole" { bus_write(out,'u',n.role as u64); }
    else if method == "GetRoleName" || method == "GetLocalizedRoleName" { bus_string(out,'s',role_name(n.role)); }
    else if method == "GetState" { states(out,n); }
    else if method == "GetIndexInParent" { bus_write(out,'i',n.index as u64); }
    else if method == "GetApplication" { reference(out,a,tree,0); }
    else if method == "GetAttributes" {
        bus_begin(out,'a',"{ss}",child);
        if n.live != 0 {
            var pair = BusIter {};
            bus_begin(child,'e',"",pair);
            bus_string(pair,'s',"live");
            bus_string(pair,'s',if n.live == 1 { "polite" } else { "assertive" });
            bus_end(child,pair);
        }
        bus_end(out,child);
    } else if method == "GetRelationSet" {
        bus_begin(out,'a',"(ua(so))",child);
        bus_end(out,child);
    } else if method == "GetChildren" {
        bus_begin(out,'a',"(so)",child);
        var at = n.first;
        while at >= 0 { reference(child,a,tree,at); at = tree.items[at].next; }
        bus_end(out,child);
    } else if method == "GetChildAtIndex" {
        let index = bus_read(args,'i') as i64;
        var at = n.first;
        while at >= 0 && tree.items[at].index != index { at = tree.items[at].next; }
        reference(out,a,tree,at);
    } else { return false; }
    return true;
}

fn bool_result(out: BusIter&,ok: bool) { bus_write(out,'b',if ok { 1 } else { 0 }); }

fn respond(a: Adapter&,tree: const AccessTree&,request: u64,out: BusIter&) -> bool {
    let path = bus_text(dbus_message_get_path(request));
    let iface = bus_text(dbus_message_get_interface(request));
    let method = bus_text(dbus_message_get_member(request));
    let sig = bus_text(dbus_message_get_signature(request));
    let at = object_index(tree,path);
    if at < 0 { return false; }
    let n = tree.items[at];
    var args = BusIter {};
    let _ = dbus_message_iter_init(request,args.data[0]);
    if iface == AT_PROPERTIES {
        if sig != "ss" && sig != "ssv" { return false; }
        let target = bus_text(bus_read(args,'s'));
        let field = bus_text(bus_read(args,'s'));
        if method == "Get" { return property(a,tree,n,target,field,out); }
        if method == "Set" && sig == "ssv" {
            var v = BusIter {};
            dbus_message_iter_recurse(args.data[0],v.data[0]);
            if at == 0 && target == AT_APP && field == "Id" { a.app_id = bus_read(v,'i'); return true; }
            if target == AT_VALUE && field == "CurrentValue" && dbus_message_iter_get_arg_type(v.data[0]) == 'd' {
                // A read-only value remains unchanged.
                let _ = perform(a,n,UI_ACTION_SET_VALUE,binary::f64_of_bits(bus_read(v,'d')));
                return true;
            }
        }
    } else if iface == AT_ACCESS {
        if method == "GetChildAtIndex" && sig != "i" { return false; }
        return accessible(a,tree,n,method,args,out);
    } else if iface == AT_APP && at == 0 && method == "GetApplicationBusAddress" {
        // Serve requests on the accessibility bus itself.
        bus_string(out,'s',"");
        return true;
    } else if iface == AT_COMPONENT {
        if method == "GrabFocus" { bool_result(out,perform(a,n,UI_ACTION_FOCUS,0.0)); return true; }
        if method == "GetSize" {
            bus_write(out,'i',(n.w as! i32) as! u64);
            bus_write(out,'i',(n.h as! i32) as! u64);
            return true;
        }
        if sig == "u" && (method == "GetPosition" || method == "GetExtents") {
            let relative = bus_read(args,'u') == 2 && n.parent >= 0;
            let x = if relative { n.x-tree.items[n.parent].x } else { n.x };
            let y = if relative { n.y-tree.items[n.parent].y } else { n.y };
            if method == "GetPosition" {
                bus_write(out,'i',(x as! i32) as! u64);
                bus_write(out,'i',(y as! i32) as! u64);
                return true;
            }
            var rect = BusIter {};
            bus_begin(out,'r',"",rect);
            bus_write(rect,'i',(x as! i32) as! u64);
            bus_write(rect,'i',(y as! i32) as! u64);
            bus_write(rect,'i',(n.w as! i32) as! u64);
            bus_write(rect,'i',(n.h as! i32) as! u64);
            bus_end(out,rect);
            return true;
        }
    } else if iface == AT_ACTION && method == "GetActions" {
        var list = BusIter {};
        bus_begin(out,'a',"(sss)",list);
        for i in action_at(n,-1) {
            var entry = BusIter {};
            bus_begin(list,'r',"",entry);
            bus_string(entry,'s',action_name(action_at(n,i)));
            bus_string(entry,'s',"");
            bus_string(entry,'s',"");
            bus_end(list,entry);
        }
        bus_end(out,list);
        return true;
    } else if iface == AT_ACTION && sig == "i" {
        let k = action_at(n,bus_read(args,'i') as i64);
        if k < 0 { return false; }
        if method == "DoAction" { bool_result(out,perform(a,n,k,0.0)); return true; }
        if method == "GetName" || method == "GetLocalizedName" { bus_string(out,'s',action_name(k)); return true; }
        if method == "GetDescription" || method == "GetKeyBinding" { bus_string(out,'s',""); return true; }
    }
    return false;
}

fn register_app(a: const Adapter&) {
    let call = bus_call(AT_REGISTRY,AT_ROOT,"org.a11y.atspi.Socket","Embed");
    var it = BusIter {};
    dbus_message_iter_init_append(call,it.data[0]);
    bus_object(it,a.name,AT_ROOT);
    bus_send(a.conn,call);
}

fn main() {
    if !file_exists("standby") {
        let conn = accessibility_bus();
        if conn == 0 { write_stderr("pen: accessibility bus unavailable\n"); exit(1);return; }
        let _ = serve_access(conn,0,0);
        return;
    }
    let session = watch_accessibility();
    if session == 0 { return; }
    var sent:i64 = 0;
    while true {
        if accessibility_enabled(session) {
            let conn = accessibility_bus();
            if conn == 0 { break; }
            // The game can keep changing while the client is away. Only
            // register after the host has published a fresh snapshot.
            if file_exists("tree") && !delete_file("tree") { bus_close(conn); break; }
            if !delete_file("standby") { bus_close(conn); break; }
            sent = serve_access(conn,session,sent);
            if !write_file_atomic("standby","") { break; }
            if dbus_connection_read_write(session,0) == 0 { break; }
            // Avoid repeatedly reconnecting to a failed AT-SPI service.
            if accessibility_enabled(session) { sleep_ms(250); }
            continue;
        }
        // Sleep on the session connection while disabled. A new
        // connection to AT-SPI registers the current tree on reactivation.
        while !accessibility_changed(session) {
            if dbus_connection_read_write(session,-1) == 0 { bus_close(session); return; }
        }
    }
    bus_close(session);
}

fn serve_access(conn:u64,session:u64,sent:i64) -> i64 {
    var a = Adapter {conn:conn,sent:sent};
    a.name.append(bus_text(dbus_bus_get_unique_name(conn)));
    var tree = AccessTree {};
    var last: i64 = 0;
    while true {
        let now = clock_ns();
        if now-last > 8000000 {
            last = now;
            var bytes: u8[>..] = [];
            if read_file("tree",0,4,bytes) == 4 && binary::u32le(bytes,0) != tree.generation {
                bytes.clear();
                var fresh = AccessTree {};
                if read_file("tree",bytes) && access_snapshot(fresh,bytes) {
                    if tree.items.len == 0 { register_app(a); }
                    notify_changes(a,tree,fresh);
                    tree.slots.clear();
                    tree.slots.append(fresh.slots);
                    tree.items.clear();
                    tree.strings.clear();
                    tree.items.append(fresh.items);
                    tree.strings.append(fresh.strings);
                    tree.generation = fresh.generation;
                    tree.focus = fresh.focus;
                }
            }
        }
        if session != 0 {
            if dbus_connection_read_write(session,0) == 0 { break; }
            if accessibility_changed(session) && !accessibility_enabled(session) { break; }
        }
        if dbus_connection_read_write(conn,8) == 0 { break; }
        for _ in 128 {
            let m = dbus_connection_pop_message(conn);
            if m == 0 { break; }
            if dbus_message_get_type(m) == 1 && tree.items.len > 0 {
                let reply = dbus_message_new_method_return(m);
                var out = BusIter {};
                dbus_message_iter_init_append(reply,out.data[0]);
                if respond(a,tree,m,out) { bus_send(conn,reply); }
                else { dbus_message_unref(reply); bus_error(conn,m); }
            }
            dbus_message_unref(m);
        }
    }
    bus_close(conn);
    return a.sent;
}

// AT-SPI Object events carry (detail, index/state, auxiliary, value, properties).
fn object_event(a: const Adapter&,key: i64,member: const u8[:],detail: const u8[:],value: i64,text: const u8[:],number: f64,child: i64) {
    let signal = bus_signal(object_path(key),"org.a11y.atspi.Event.Object",member);
    var out = BusIter {};
    dbus_message_iter_init_append(signal,out.data[0]);
    bus_string(out,'s',detail);
    bus_write(out,'i',value as! u64);
    bus_write(out,'i',0);
    if child >= 0 {
        var v = BusIter {};
        bus_begin(out,'v',"(so)",v);
        bus_object(v,a.name,object_path(child));
        bus_end(out,v);
    } else if detail == "accessible-value" { variant_double(out,number); }
    else { variant_string(out,text); }
    var props = BusIter {};
    bus_begin(out,'a',"{sv}",props);
    bus_end(out,props);
    bus_send(a.conn,signal);
}

fn changed_state(a: const Adapter&,key: i64,old: u64,now: u64,bit: i64,name: const u8[:]) {
    let mask = state_bit(bit);
    if ((old^now)&mask) != 0 {
        object_event(a,key,"StateChanged",name,if (now&mask) != 0 { 1 } else { 0 },"",0.0,-1);
    }
}

fn notify_changes(a: const Adapter&,old: const AccessTree&,tree: const AccessTree&) {
    let before = if old.items.len == 0 { -1 } else { old.items[old.focus].key };
    let focus = tree.items[tree.focus].key;
    if before >= 0 && before != focus { changed_state(a,before,state_bit(12),0,12,"focused"); }
    for j in old.items.len {
        let n = old.items[old.items.len-1-j];
        if n.parent < 0 { continue; }
        let was = old.items[n.parent].key;
        let i = access_index(tree,n.key);
        if i < 0 || tree.items[tree.items[i].parent].key != was || tree.items[i].index != n.index {
            object_event(a,was,"ChildrenChanged","remove",n.index,"",0.0,n.key);
            if i < 0 { changed_state(a,n.key,0,state_bit(6),6,"defunct"); }
        }
    }
    for n in tree.items {
        if n.parent < 0 { continue; }
        let parent = tree.items[n.parent].key;
        let i = access_index(old,n.key);
        if i < 0 || old.items[old.items[i].parent].key != parent || old.items[i].index != n.index {
            object_event(a,parent,"ChildrenChanged","add",n.index,"",0.0,n.key);
        }
        let name = access_text(tree,n.name);
        let text = access_text(tree,n.text);
        var announce = i < 0;
        if i >= 0 {
            let prev = old.items[i];
            if name != access_text(old,prev.name) {
                object_event(a,n.key,"PropertyChange","accessible-name",0,name,0.0,-1);
                announce = true;
            }
            if access_text(tree,n.description) != access_text(old,prev.description) {
                object_event(a,n.key,"PropertyChange","accessible-description",0,access_text(tree,n.description),0.0,-1);
            }
            if n.numeric && n.value != prev.value {
                object_event(a,n.key,"PropertyChange","accessible-value",0,"",n.value,-1);
            }
            if text != access_text(old,prev.text) { announce = true; }
            changed_state(a,n.key,prev.states,n.states,4,"checked");
            changed_state(a,n.key,prev.states,n.states,8,"enabled");
            changed_state(a,n.key,prev.states,n.states,10,"expanded");
            changed_state(a,n.key,prev.states,n.states,23,"selected");
            changed_state(a,n.key,prev.states,n.states,24,"sensitive");
        }
        if n.live > 0 && announce {
            object_event(a,n.key,"Announcement","",if n.live == 1 { 1 } else { 2 },if text.len > 0 { text } else { name },0.0,-1);
        }
    }
    if before != focus { changed_state(a,focus,0,state_bit(12),12,"focused"); }
}
