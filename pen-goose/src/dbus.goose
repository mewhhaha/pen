// Linux accessibility device. libdbus supplies the transport and wire
// types. We consume requests on this process's private connection.
import std;
import os;

extern "libc.so.6" {
    fn bus_strlen(p: u64,limit: u64) -> u64 = "strnlen";
    fn bus_memcpy(dst: u8&,p: u64,n: u64) -> u64 = "memcpy";
    fn bus_strdup(src: const u8&) -> u64 = "strdup";
    fn bus_free(p: u64) = "free";
}

extern "libdbus-1.so.3" {
    fn dbus_bus_get_private(kind: i32,error: u64) -> u64;
    fn dbus_connection_open_private(address: const u8&,error: u64) -> u64;
    fn dbus_bus_add_match(conn:u64,rule:const u8&,error:u64);
    fn dbus_bus_register(conn: u64,error: u64) -> i32;
    fn dbus_bus_get_unique_name(conn: u64) -> u64;
    fn dbus_connection_set_exit_on_disconnect(conn: u64,exit_on_disconnect: i32);
    fn dbus_connection_close(conn: u64);
    fn dbus_connection_unref(conn: u64);
    fn dbus_connection_read_write(conn: u64,timeout: i32) -> i32;
    fn dbus_connection_pop_message(conn: u64) -> u64;
    fn dbus_connection_flush(conn: u64);
    fn dbus_connection_send(conn: u64,message: u64,serial: u64) -> i32;
    fn dbus_connection_send_with_reply_and_block(conn: u64,message: u64,ms: i32,error: u64) -> u64;

    fn dbus_message_new_method_call(dst: const u8&,path: const u8&,iface: const u8&,member: const u8&) -> u64;
    fn dbus_message_new_signal(path: const u8&,iface: const u8&,member: const u8&) -> u64;
    fn dbus_message_new_method_return(msg: u64) -> u64;
    fn dbus_message_new_error(msg: u64,name: const u8&,detail: const u8&) -> u64;
    fn dbus_message_unref(msg: u64);
    fn dbus_message_get_type(msg: u64) -> i32;
    fn dbus_message_get_interface(msg: u64) -> u64;
    fn dbus_message_get_path(msg: u64) -> u64;
    fn dbus_message_get_member(msg: u64) -> u64;
    fn dbus_message_get_signature(msg: u64) -> u64;
    fn dbus_message_iter_init(msg: u64,it: u64&) -> i32;
    fn dbus_message_iter_next(it: u64&) -> i32;
    fn dbus_message_iter_get_arg_type(it: u64&) -> i32;
    fn dbus_message_iter_get_basic(it: u64&,value: u64&);
    fn dbus_message_iter_recurse(it: u64&,sub: u64&);
    fn dbus_message_iter_init_append(msg: u64,it: u64&);
    fn dbus_message_iter_append_basic(it: u64&,kind: i32,value: const u64&) -> i32;
    fn dbus_message_iter_open_container(it: u64&,kind: i32,sig: u64,sub: u64&) -> i32;
    fn dbus_message_iter_close_container(it: u64&,sub: u64&) -> i32;
}

// DBusMessageIter is opaque. Its public ABI reserves 14 64-bit words or fewer.
struct BusIter { data: u64[16] = [0;16] }

fn bus_text(p: u64) -> u8[>..] {
    var out: u8[>..] = [];
    if p == 0 { return out; }
    let n = bus_strlen(p,1048576);
    if n > 0 {
        out.resize(n as i64,0);
        let _ = bus_memcpy(out[0],p,n);
    }
    return out;
}

fn terminated(s: const u8[:]) -> u8[>..] {
    var z: u8[>..] = [];
    z.append(s);
    z.push(0);
    return z;
}

fn bus_send(conn: u64,msg: u64) {
    if msg == 0 { return; }
    let _ = dbus_connection_send(conn,msg,0);
    dbus_message_unref(msg);
}

fn bus_call(address: const u8[:],path: const u8[:],iface: const u8[:],method: const u8[:]) -> u64 {
    let a = terminated(address);
    let b = terminated(path);
    let c = terminated(iface);
    let d = terminated(method);
    return dbus_message_new_method_call(a[0],b[0],c[0],d[0]);
}

fn bus_signal(path: const u8[:],iface: const u8[:],member: const u8[:]) -> u64 {
    let a = terminated(path);
    let b = terminated(iface);
    let c = terminated(member);
    return dbus_message_new_signal(a[0],b[0],c[0]);
}

fn bus_error(conn: u64,request: u64) {
    let name = terminated("org.freedesktop.DBus.Error.UnknownMethod");
    let detail = terminated("Unsupported interface or arguments");
    bus_send(conn,dbus_message_new_error(request,name[0],detail[0]));
}

fn bus_close(conn: u64) {
    dbus_connection_close(conn);
    dbus_connection_unref(conn);
}

fn bus_read(it: BusIter&,kind: i32) -> u64 {
    var value: u64 = 0;
    if dbus_message_iter_get_arg_type(it.data[0]) != kind { return 0; }
    dbus_message_iter_get_basic(it.data[0],value);
    let _ = dbus_message_iter_next(it.data[0]);
    return value;
}

fn bus_write(it: BusIter&,kind: i32,value: u64) {
    let _ = dbus_message_iter_append_basic(it.data[0],kind,value);
}

fn bus_string(it: BusIter&,kind: i32,s: const u8[:]) {
    let z = terminated(s);
    let ptr = bus_strdup(z[0]);
    bus_write(it,kind,ptr);
    bus_free(ptr);
}

fn bus_begin(it: BusIter&,kind: i32,signature: const u8[:],child: BusIter&) {
    var sig: u64 = 0;
    if signature.len > 0 {
        let s = terminated(signature);
        sig = bus_strdup(s[0]);
    }
    let _ = dbus_message_iter_open_container(it.data[0],kind,sig,child.data[0]);
    if sig != 0 { bus_free(sig); }
}

fn bus_end(it: BusIter&,child: BusIter&) {
    let _ = dbus_message_iter_close_container(it.data[0],child.data[0]);
}

fn bus_object(it: BusIter&,name: const u8[:],path: const u8[:]) {
    var pair = BusIter {};
    bus_begin(it,'r',"",pair);
    bus_string(pair,'s',name);
    bus_string(pair,'o',path);
    bus_end(it,pair);
}

fn accessibility_bus() -> u64 {
    var address: u8[>..] = [];
    if !env("AT_SPI_BUS_ADDRESS",address) || address.len == 0 {
        let session = dbus_bus_get_private(0,0);
        if session == 0 { return 0; }
        dbus_connection_set_exit_on_disconnect(session,0);
        let call = bus_call("org.a11y.Bus","/org/a11y/bus","org.a11y.Bus","GetAddress");
        let answer = dbus_connection_send_with_reply_and_block(session,call,1500,0);
        dbus_message_unref(call);
        if answer != 0 {
            var it = BusIter {};
            if dbus_message_iter_init(answer,it.data[0]) != 0 { address.append(bus_text(bus_read(it,'s'))); }
            dbus_message_unref(answer);
        }
        bus_close(session);
    }
    if address.len == 0 { return 0; }
    address.push(0);
    let conn = dbus_connection_open_private(address[0],0);
    if conn == 0 { return 0; }
    dbus_connection_set_exit_on_disconnect(conn,0);
    if dbus_bus_register(conn,0) == 0 { bus_close(conn); return 0; }
    return conn;
}

// Subscribe before reading the initial value so enabling accessibility
// during launch cannot leave a running window without a tree.
fn watch_accessibility() -> u64 {
    let session = dbus_bus_get_private(0,0);
    if session != 0 {
        dbus_connection_set_exit_on_disconnect(session,0);
        let rule = terminated("type='signal',sender='org.a11y.Bus',path='/org/a11y/bus',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',arg0='org.a11y.Status'");
        dbus_bus_add_match(session,rule[0],0);
    }
    return session;
}

fn accessibility_enabled(session:u64) -> bool {
    let call = bus_call("org.a11y.Bus","/org/a11y/bus","org.freedesktop.DBus.Properties","Get");
    var fields = BusIter {};
    dbus_message_iter_init_append(call,fields.data[0]);
    bus_string(fields,'s',"org.a11y.Status");
    bus_string(fields,'s',"IsEnabled");
    let reply = dbus_connection_send_with_reply_and_block(session,call,1500,0);
    dbus_message_unref(call);
    if reply == 0 { return false; }
    var enabled = false;
    if dbus_message_iter_init(reply,fields.data[0]) != 0 && dbus_message_iter_get_arg_type(fields.data[0]) == 'v' {
        var value = BusIter {};
        dbus_message_iter_recurse(fields.data[0],value.data[0]);
        enabled = bus_read(value,'b') != 0;
    }
    dbus_message_unref(reply);
    return enabled;
}

fn accessibility_changed(session:u64) -> bool {
    var changed = false;
    while true {
        let signal = dbus_connection_pop_message(session);
        if signal == 0 { return changed; }
        if dbus_message_get_type(signal) == 4 && bus_text(dbus_message_get_member(signal))[..] == "PropertiesChanged" {
            changed = true;
        }
        dbus_message_unref(signal);
    }
    return changed;
}
