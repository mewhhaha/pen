// Both the AOT host and the native device validate the same in-memory
// payload. The manifest, file paths and severity rules stay on the host.
import binary;
import window_wire;
import gpu_wire;
import recipe_wire;
import asset_data;
import geometry;
import recipe;
import texture;

fn check_payload(op: u32, raw: u8[:]) -> bool {
    if op == G_CHECK_GTEX {
        var tex = TextureInfo {};
        var pixels: u8[>..] = [];
        return read_gtex(raw,pixels,tex);
    }
    if op == G_CHECK_MESH {
        var pool = AssetStore {};
        reset_geometry(pool,1);
        return read_mesh(raw,pool,0);
    }
    if op == G_CHECK_SOUND {
        var samples: f32[>..] = [];
        return render_recipe(raw,samples) >= 0;
    }
    return false;
}

// Oversize assets and hosts without a matching device use the same local
// check. A reply is always one word, including for malformed input.
fn validate_payload(device: bool, op: u32, raw: u8[:]) -> bool {
    if !device || raw.len == 0 || raw.len > G_CHUNK { return check_payload(op,raw); }
    send_word(WINDOW_GPU);
    send_asset(op,raw);
    var reply: u8[>..] = [];
    return read_exact(reply,4) && binary::u32le(reply,0) == 1;
}
