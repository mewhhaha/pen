// Native-only generation for loose meshes. Restrict work to the first
// eligible draw and allow a flat view to upgrade to a perspective view.
import std;
import asset_data;
import geometry;
import mesh_format;
import mesh_pack;
import mesh_cache;
import recipe_wire;
import sha256;

fn load_cluster_block(rec: MeshRec&, data: const u8[:], out: u8[>..]&) -> bool {
    var m = MeshLayout {};
    var cursor: i64 = 0;
    if !mesh_cluster_layout(data,cursor,4,m) || cursor != data.len ||
       m.cluster_indices.count != rec.idx_count ||
       !mesh_clusters_valid(data,m.clusters,m.cluster_indices,rec.vert_count) ||
       !mesh_clusters_valid(data,m.dag,m.dag_indices,rec.vert_count) { return false; }
    if rec.clusters[0].count == 0 {
        rec.clusters[0] = read_clusters(data,m.clusters,m.cluster_indices,out);
    }
    rec.clusters[1] = read_clusters(data,m.dag,m.dag_indices,out);
    return true;
}

fn prepare_loose(assets: AssetStore&, mesh: i64, perspective: bool, streaming: bool) {
    var rec = assets.meshes[mesh];
    if rec.idx_count < 384 || rec.clusters[1].count > 0 { return; }
    let dag = perspective && rec.idx_count >= 768*3;
    if rec.tried_dag || (!dag && (rec.tried_flat || rec.clusters[0].count > 0)) { return; }
    rec.tried_flat = true;
    rec.tried_dag = dag;

    let points = assets.positions[rec.pos_start..rec.pos_start+rec.vert_count*3];
    let indices = assets.indices[rec.idx_start..rec.idx_start+rec.idx_count];
    // Hash each stream separately so their boundary is unambiguous. Colors,
    // UVs and materials have no influence on the hierarchy.
    let xyz = sha256_bytes(bytes_of(points));
    let faces = sha256_bytes(bytes_of(indices));
    let digest = sha256_bytes(bytes_of([xyz,faces]));
    let kind = if dag { "hierarchy-v1" } else { "flat-v1" };
    var data: u8[>..] = [];
    if !mesh_cache_read(kind,digest,data) || !load_cluster_block(rec,data,assets.clusters) {
        data.clear();
        if !assets.native_meshes || !request_clusters(points,indices,dag,streaming,data) {
            data.clear();
            mesh_bake(points,indices,0,dag,data);
        }
        if load_cluster_block(rec,data,assets.clusters) { mesh_cache_write(kind,digest,data); }
    }
    assets.meshes[mesh] = rec;
}
