// The same isolated player invocation owns the report queue on all
// platforms. It checks consent again just before handing off each body.
import std;
import os;
import transport;
import program;

root struct Delivery {
    worker:Connection=Connection {},
    background:bool=false,
    next_poll:i64=0,
    sending:bool=false,
    ready:bool=false,
    request:u8[>..]=[],
    tool:u8[>..]=[],
}
var delivery=Delivery {};

// Only the initial queue snapshot runs before play. The parent never
// waits on curl or relies on a previous worker's view of consent.
fn start_delivery(request:const u8[:]) -> bool {
    if delivery.sending || delivery.background { return false; }
    let game,data,ok=split_once(request,0 as u8);
    var file:u8[>..]=[];
    if !ok || game.len==0 || data.len==0 || !current_program(file) { return false; }
    let words:const u8[:][3]=["send-reports",game,data];
    if !open_command(delivery.worker,file,words,30000) { return false; }
    var ready:u8[>..]=[];
    if !device_read(delivery.worker,ready,1) || ready.len!=1 || ready[0]!=1 {
        return close_device(delivery.worker)==0;
    }
    delivery.background=true;
    return true;
}

// Reap a finished sender while a long game runs. Exiting never
// waits on a transfer and this check is inactive outside that window.
fn poll_delivery(now:i64) {
    if !delivery.background || now<delivery.next_poll { return; }
    delivery.next_poll=now+1000000000;
    if !worker_running(delivery.worker) {
        release_worker(delivery.worker);
        delivery.background=false;
    }
}

fn post_report(message:const u8[:]) -> bool {
    let fields=split(message,0 as u8);
    if fields.len!=4 || fields[3].len==0 { return false; }
    let kind=fields[0];
    if kind!="crash" && kind!="performance" { return false; }
    if delivery.tool.len==0 && !find_tool("curl",delivery.tool) { return false; }
    let mime=if kind=="crash" { "text/plain; charset=utf-8" } else { "application/json" };
    let ct=str("Content-Type: ",mime);
    let id=str("X-Pen-Report: ",kind);
    let title=str("X-Pen-Game: ",fields[1]);
    let args:const u8[:][22]=["-q","--globoff","--disallow-username-in-url","--silent","--show-error",
        "--fail","--max-time","30","--proto","=https,http","--header",ct,"--header",id,"--header",title,
        "--output",DISCARD_FILE,"--data-binary","@-","--url",fields[2]];
    var child=Connection {};
    if !open_command(child,delivery.tool,args) { return false; }
    let sent=device_write(child,fields[3]);
    return close_device(child,35000)==0 && sent;
}

// Match the Linux launcher protocol. A request ends when the worker
// asks for its nine-digit completion code.
fn delivery_reply(out:u8[>..]&, size:i64) -> bool {
    if size!=9 || delivery.request.len==0 || delivery.request[delivery.request.len-1]!=0 { return false; }
    let message=delivery.request[..delivery.request.len-1];
    var ok=false;
    if !delivery.ready && message=="ready" {
        write_stdout("\x01");
        flush_stdout();
        delivery.ready=true;
        ok=true;
    } else if delivery.ready { ok=post_report(message); }
    delivery.request.clear();
    out.append(if ok { "000000000" } else { "000000001" });
    return true;
}
