// Both the packager and native renderer store derived mesh data here.
// Change the caller's directory version when its output rules change.
// Cache failures leave the original build and render paths available.
import std;
import os;
import assets;
import asset_cache;
import sha256;

fn mesh_cache_path(kind: const u8[:], digest: const Sha256Digest&, writing: bool, path: u8[>..]&) -> bool {
    if !platform_cache_root(path) { return false; }
    path.append("/meshlets/");
    path.append(kind);
    if writing && !ensure_directory(path) { return false; }
    path.push('/');
    append_sha256_hex(path,digest);
    return true;
}

fn mesh_cache_read(kind: const u8[:], digest: const Sha256Digest&, out: u8[>..]&) -> bool {
    var path: u8[>..] = [];
    if mesh_cache_path(kind,digest,false,path) && read_file(path,out) && out.len > 64 {
        let end = out.len-64;
        let check = sha256_bytes(out[..end]);
        if out[end..end+32] == digest.bytes[..] && out[end+32..] == check.bytes[..] {
            out.resize(end,0);
            return true;
        }
    }
    out.clear();
    return false;
}

fn mesh_cache_write(kind: const u8[:], digest: const Sha256Digest&, data: u8[>..]&) {
    var path: u8[>..] = [];
    if !mesh_cache_path(kind,digest,true,path) { return; }
    let size = data.len;
    let check = sha256_bytes(data);
    data.append(digest.bytes);
    data.append(check.bytes);
    let _ = write_file_atomic(path,data);
    data.resize(size,0);
}
