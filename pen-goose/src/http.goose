// One request per connection. Only the network device owns sockets. The
// compiled host checks the authority, parses the request and serves files.
import std;
import os;
import binary;
import window_wire;
import text_util;
import launcher;

const FREE_PORT: u32 = 65536;

root struct LocalRequest {
    path: u8[>..] = [],
    method: u8[>..] = [],
    body: u8[>..] = [],
    own: bool = false,
    own_origin: bool = true,
    json_body: bool = false,
}

fn local_port(index: i64) -> u32,bool {
    var value: u8[>..] = [];
    if index >= arg_count() { return 0,false; }
    arg(index,value);
    let port,ok = parse_int(value);
    if !ok || port < 0 || port > 65535 { return 0,false; }
    return port as u32,true;
}

fn local_host(name: const u8[:], port: u32) -> bool {
    return str_eq_ci(name,str("127.0.0.1:",port)) || str_eq_ci(name,str("localhost:",port)) ||
           str_eq_ci(name,str("[::1]:",port));
}

fn local_path(url: const u8[:], out: u8[>..]&) -> bool {
    if url.len == 0 || url[0] != '/' { return false; }
    var i: i64 = 1;
    while i < url.len && url[i] != '?' {
        if url[i] == '%' {
            if i+2 >= url.len { return false; }
            let a = ascii::hex_value(url[i+1]);
            let b = ascii::hex_value(url[i+2]);
            if a < 0 || b < 0 { return false; }
            out.push((16*a+b) as u8);
            i += 3;
        } else {
            out.push(url[i]);
            i += 1;
        }
    }
    return out.len == 0 || safe_relative(out);
}

fn local_headers(req: LocalRequest&, bytes: const u8[:], port: u32) -> i64 {
    var first = true;
    var length: i64 = -1;
    var host = false;
    var origin = false;
    var kind = false;
    for line in split(bytes,'\n') {
        if first {
            first = false;
            let space = find(line," ");
            if space <= 0 { return -1; }
            let rest = line[space+1..];
            let end = find(rest," ");
            if end <= 0 || !local_path(rest[..end],req.path) { return -1; }
            req.method.append(line[..space]);
            continue;
        }
        let sep = find(line,":");
        if sep <= 0 { return -1; }
        let key = line[..sep];
        let value = trim(line[sep+1..]);
        if str_eq_ci(key,"Host") {
            if host { return -1; }
            host = true;
            req.own = local_host(value,port);
        } else if str_eq_ci(key,"Content-Length") {
            if length >= 0 { return -1; }
            let n,ok = parse_int(value);
            if !ok || n < 0 || n > 65536 { return -1; }
            length = n;
        } else if str_eq_ci(key,"Origin") {
            if origin { return -1; }
            origin = true;
            req.own_origin = starts_with(value,"http://") && local_host(value[7..],port);
        } else if str_eq_ci(key,"Content-Type") {
            if kind { return -1; }
            kind = true;
            let end = find(value,";");
            req.json_body = str_eq_ci(trim(value[..if end < 0 { value.len } else { end }]),"application/json");
        } else if str_eq_ci(key,"Transfer-Encoding") { return -1; }
    }
    return max(0,length);
}

fn http_chunk(data: const u8[:]) {
    if data.len == 0 { return; }
    send_word(data.len as u32);
    write_stdout(data);
}

fn http_reply(status: const u8[:], mime: const u8[:], data: const u8[:]) {
    http_chunk(str("HTTP/1.1 ",status,"\r\nContent-Type: ",mime,"\r\nContent-Length: ",data.len,
                   "\r\nCache-Control: no-store\r\nConnection: close\r\nX-Content-Type-Options: nosniff",
                   "\r\nCross-Origin-Opener-Policy: same-origin\r\nCross-Origin-Embedder-Policy: require-corp\r\n\r\n"));
    http_chunk(data);
    send_word(0);
}

fn http_text(status: const u8[:], data: const u8[:]) {
    http_reply(status,"text/plain; charset=utf-8",data);
}

fn http_file(root: const u8[:], path: const u8[:], mime: const u8[:]) {
    var full: u8[>..] = [];
    var body: u8[>..] = [];
    if safe_relative(path) && resolve_path(str(root,"/",path),full) && within_root(full,root) &&
       file_exists(full) && read_file(full,body) {
        http_reply("200 OK",mime,body);
    } else { http_text("404 Not Found","file unavailable"); }
}

fn local_open(choice: u32, label: const u8[:]) -> u32 {
    // On Linux the launcher already handed the stream to the socket
    // worker. The portable CLI must switch after the final GPU reply.
    var pipe: u8[>..] = [];
    if env("PEN_HTTP_PIPE",pipe) && pipe[..] == "pen:http" && !write_file("pen:http","open") { return 0; }
    var bytes: u8[>..] = [];
    send_word(choice);
    if !read_exact(bytes,4) { return 0; }
    let port = binary::u32le(bytes,0);
    if port == 0 { write_stderr("could not bind a loopback port\n"); return 0; }
    write_stderr(str(label,": http://127.0.0.1:",port,"/ (Ctrl+C to stop)\n"));
    return port;
}

// A false return marks a dropped connection or malformed request.
// EOF on the device pipe ends the server.
fn local_request(port: u32, req: LocalRequest&) -> bool,bool {
    var bytes: u8[>..] = [];
    var word: u8[>..] = [];
    var body: i64 = -1;
    var size: i64 = 0;
    while true {
        if !read_exact(word,4) { return false,false; }
        let n = binary::u32le(word,0) as i64;
        if n == 0 { return true,false; }
        if n > 65536 || !read_until_size(bytes,bytes.len+n) { return false,false; }
        if body < 0 {
            let at = find(bytes,"\r\n\r\n");
            if at >= 0 {
                body = at+4;
                size = local_headers(req,bytes[..at],port);
            }
            if size < 0 || body > 16384 || (body < 0 && bytes.len >= 16384) {
                http_text("400 Bad Request","invalid request");
                return true,false;
            }
        }
        if body >= 0 && bytes.len >= body+size {
            if !req.own {
                http_text("403 Forbidden","this server answers to its loopback address and port only");
                return true,false;
            }
            req.body.append(bytes[body..body+size]);
            return true,true;
        }
        send_word(0xffffffff);
    }
    return false,false;
}
