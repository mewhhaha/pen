// A device decoding one loose mesh owns a private AssetStore. Send only
// its copied numeric pools. A packaged mesh with UV1 or vertex colors
// keeps the original JSON and would require a second decode in the host.
import std;
import binary;
import asset_data;

fn mesh_section(out: u8[>..]&, data: const u8[:]) {
    binary::write_u32le(out,data.len as u32);
    out.append(data);
}

fn mesh_payload(a: AssetStore&, out: u8[>..]&) {
    mesh_section(out,to_bytes(a.meshes));
    mesh_section(out,to_bytes(a.positions));
    mesh_section(out,to_bytes(a.normals));
    mesh_section(out,to_bytes(a.uvs));
    mesh_section(out,to_bytes(a.attributes));
    mesh_section(out,to_bytes(a.indices));
    mesh_section(out,a.rigs);
    mesh_section(out,a.clusters);
}

// Device and CLI are built together. The image is private to this exchange
// and is never read from a game, package, or disk cache.
fn mesh_data(raw: const u8[:], at: i64&) -> const u8[:] {
    if at+4 > raw.len { at = raw.len+1; return raw[..0]; }
    let n = binary::u32le(raw,at) as i64;
    let first = at+4;
    at = first+n;
    if at > raw.len { return raw[..0]; }
    return raw[first..at];
}

fn mesh_receive(a: AssetStore&, index: i64, data: const u8[:]) -> bool {
    var at: i64 = 0;
    let records,ok = from_bytes<MeshRec[]>(mesh_data(data,at));
    if !ok || records.len != 1 { return false; }
    var rec = records[0];
    let positions,p = from_bytes<f32[]>(mesh_data(data,at));
    let normals,n = from_bytes<f32[]>(mesh_data(data,at));
    let uvs,u = from_bytes<f32[]>(mesh_data(data,at));
    let attrs,v = from_bytes<f32[]>(mesh_data(data,at));
    let indices,i = from_bytes<u32[]>(mesh_data(data,at));
    let rigs = mesh_data(data,at);
    let groups = mesh_data(data,at);
    if !p || !n || !u || !v || !i || at != data.len || !rec.loaded ||
       positions.len != 3*rec.vert_count || normals.len != positions.len ||
       uvs.len != 2*rec.vert_count || indices.len < rec.idx_count || rigs.len != rec.rig_bytes {
        return false;
    }

    rec.pos_start = a.positions.len;
    rec.norm_start = a.normals.len;
    rec.uv_start = a.uvs.len;
    rec.idx_start = a.indices.len;
    let start = a.attributes.len;
    if rec.attributes >= 0 { rec.attributes += start; }
    if rec.tangents >= 0 { rec.tangents += start; }
    if rec.joints >= 0 { rec.joints += start; }
    if rec.weights >= 0 { rec.weights += start; }
    if rec.uv1 >= 0 { rec.uv1 += start; }
    if rec.colors >= 0 { rec.colors += start; }
    if rec.morphs >= 0 { rec.morphs += start; }
    if rec.instances >= 0 { rec.instances += start; }
    if rec.rig >= 0 { rec.rig += a.rigs.len; }
    for &range in rec.clusters {
        if range.count > 0 {
            range.descriptors += a.clusters.len;
            range.indices += a.clusters.len;
        }
    }
    rec.attempted = true;
    a.positions.append(positions);
    a.normals.append(normals);
    a.uvs.append(uvs);
    a.attributes.append(attrs);
    a.indices.append(indices);
    a.rigs.append(rigs);
    a.clusters.append(groups);
    a.meshes[index] = rec;
    return true;
}
