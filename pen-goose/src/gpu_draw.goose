// Geometry and draw ranges shared by color, depth and motion passes.
struct MeshBuffers {
    vertex: u32 = 0,
    index: u32 = 0,
    deltas: u32 = 0,
    skin: u32 = 0,
    instances: u32 = 0,
    instance_count: u32 = 0,
    vertices: u32 = 0,
    indices: u32 = 0,
    sphere: f32[4] = [0.0;4],
}

struct MeshDraw {
    source: i64,
    first: u32 = 0, count: u32 = 0,
    hidden: bool = false,
    vertex: u32,
    vertex_offset: u32 = 0,
    mesh: i64,
    material: i64,
    pipeline: u32,
    depth_pipeline: u32,
    visible: u32 = 0,
    weighted: bool = false,
    casts: bool,
    marks: u32,
    skin_group: u32,
    offset: u32,
    sort_depth: f64 = 0.0,
    translucent: bool,
}
