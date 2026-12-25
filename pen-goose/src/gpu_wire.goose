// Device instructions emitted by the Goose renderer. Registers name
// resources inside one player and never contain process-local pointers.
// Values for formats, usage masks and primitive state follow webgpu.h 29.
// Every scalar is a little-endian 32-bit word. Byte strings have a length
// word and no implicit alignment.
// Set in the size word when checking a replacement frame. The device
// uses temporary registrations and returns a verdict instead of pixels.
const G_TRIAL: u32 = 0x80000000;
// Large uploads can span several length-prefixed chunks. Each ends on
// an instruction boundary. Only the last one submits and reads the frame.
const G_MORE: u32 = 0x40000000;
// A console preview uses isolated resources like a trial, but returns
// its color attachment to the console. Only set on the first chunk.
const G_PREVIEW: u32 = 0x20000000;
// CPU asset validation, before an optional graphics adapter is opened.
// WGSL returns a byte count and a UTF-8 diagnostic, zero for success
// or a sentinel when using the stock library without the offline API.
const G_CHECK_WGSL: u32 = 0x3ffffff5;
const G_NO_WGSL_VALIDATOR: u32 = 0xffffffff;
const G_WGSL_DIAGNOSTIC: i64 = 65536;
const G_CHECK_GTEX: u32 = 0x3ffffff6;
const G_CHECK_MESH: u32 = 0x3ffffff7;
const G_CHECK_SOUND: u32 = 0x3ffffff8;
// Only devices advertising G_FEATURE_RECIPES accept the asset requests.
// Instance expansion is a separate exchange between frames. Texture
// metadata is requested between chunks and consumed by G_DECODED_TEXELS.
const G_EXPAND_INSTANCES: u32 = 0x3ffffff9;
const G_DECODE_TEXTURE: u32 = 0x3ffffffa;
const G_FEATURE_RECIPES: u32 = 0x10000000;
// Offscreen playback can hold one completion at the device while
// the guest runs. Only the matching collection request has a reply.
const G_FEATURE_OVERLAP: u32 = 0x04000000;
// The D3D12 backend passes the original clip w to the pixel shader.
const G_FEATURE_CLIP_W: u32 = 0x02000000;
const G_QUEUE_FRAME: u32 = 0x3ffffff0;
const G_COLLECT_FRAME: u32 = 0x3fffffef;
// Late-load hints and mesh decoding are only exchanged between frames.
const G_FEATURE_PREPARE: u32 = 0x08000000;
// Before the opening frame, send image bytes for speculative decoding.
// A zero-length request drains this batch and discards any unused results.
const G_FEATURE_OPEN_IMAGE: u32 = 0x01000000;
const G_OPEN_IMAGE: u32 = 0x3fffffee;
const G_OPEN_LIMIT: i64 = 64;
const G_OPEN_BYTES: i64 = 16*1024*1024;
const G_PRELOAD_MIN: i64 = 32768;
const G_PRELOAD_LIMIT: i64 = 128;
const G_PREPARE_IMAGE: u32 = 0x3ffffff4;
const G_DECODE_MESH: u32 = 0x3ffffff3;
const G_PREPARE_MESH: u32 = 0x3ffffff2;
// A meshlet cache miss can also occur during a streamed frame.
const G_BAKE_MESH: u32 = 0x3ffffff1;
// Reserved control exchange before preparing the first GPU frame.
const G_QUERY_STARTUP: u32 = 0x3ffffffb;
const G_QUERY_HARDWARE: u32 = 0x3ffffffc;
const G_QUERY_ADAPTER: u32 = 0x3ffffffd;
const G_CHECK_SHADER: u32 = 0x3ffffffe;
// Returns feature bits followed by the storage binding budget in bytes.
// Pen requests WebGPU's default limit, clamped to the available capacity.
const G_STORAGE_BUDGET: u32 = 134217728;
const G_QUERY_FEATURES: u32 = 0x3fffffff;
// HDR devices additionally return the selected color space, headroom
// and SDR white in nits. All values are copied as 32-bit words.
const G_FEATURE_HDR: u32 = 0x20000000;
const G_EXTENDED_SRGB: u32 = 1;
const G_SCRGB: u32 = 2;
const G_HDR10: u32 = 3;
struct GpuDisplay {
    space: u32 = 0,
    headroom: f32 = 1.0,
    white: f32 = 203.0,
}
// The low bits describe KTX compression families.
const G_FEATURE_RAY_QUERY: u32 = 0x40000000;
const G_FEATURE_MULTI_DRAW: u32 = 0x80000000;
const G_CHUNK: i64 = 8388608;
const G_BUFFER: u32 = 1;
const G_TEXTURE: u32 = 2;
// The last sampler word is the anisotropy limit, or zero to clamp to mip 0.
const G_SAMPLER: u32 = 3;
const G_SHADER: u32 = 4;
const G_LAYOUT: u32 = 5;
const G_GROUP: u32 = 6;
const G_PIPELINE: u32 = 7;
const G_VIEW: u32 = 8;
const G_COMPUTE: u32 = 9;
const G_DROP: u32 = 10;
const G_UPLOAD: u32 = 11;
const G_TEXELS: u32 = 12;
const G_BEGIN: u32 = 13;
const G_END: u32 = 14;
const G_SET_PIPELINE: u32 = 15;
const G_SET_GROUP: u32 = 16;
const G_VERTEX: u32 = 17;
const G_INDEX: u32 = 18;
const G_DRAW: u32 = 19;
const G_DRAW_INDEXED: u32 = 20;
const G_VIEWPORT: u32 = 21;
const G_SCISSOR: u32 = 22;
const G_COPY: u32 = 23;
const G_DISPATCH: u32 = 24;
const G_READ: u32 = 25;
const G_STENCIL_REFERENCE: u32 = 26;
const G_BLEND_COLOR: u32 = 27;
const G_SUBMIT: u32 = 28;
// Headless lightmap readback. Texture, width, row count and first row.
const G_READ_RGBA32F: u32 = 29;
// Buffer and byte offset. The GPU supplies the five indexed draw arguments.
const G_DRAW_INDEXED_INDIRECT: u32 = 30;
// Buffer, offset, byte count. Use this for the unused tail of a new seed.
const G_CLEAR_BUFFER: u32 = 31;
// Optional native frame timestamps. The first mark starts a frame. Each
// subsequent mark closes the indicated interval in DevtoolsFrame order.
// A timed read returns six f32 milliseconds after the usual pixel bytes.
const G_STAMP: u32 = 32;
// Native only. Request CPU durations and bundle counts after the usual reply.
const G_SUBMISSION: u32 = 33;
const G_SHADOW_PASS: u32 = 34;
// Packed indexed draws, optional GPU count buffer (0 for flat lists), limit.
const G_MULTI_INDEXED: u32 = 35;
// BLAS references a range in a packed Float32x3 vertex buffer.
// TLAS contains a BLAS register and a row-major 3x4 matrix per instance.
const G_BLAS: u32 = 36;
const G_TLAS: u32 = 37;
// One pipeline, followed by (bind group 0, workgroups x) pairs, y = z = 1.
const G_DISPATCH_BATCH: u32 = 38;
const G_DECODED_TEXELS: u32 = 39;
// Copy the first n bytes between two different buffers in the current encoder.
const G_COPY_BUFFER: u32 = 40;
// Submit completed views before overwriting shared camera and draw uniforms.
const G_CAMERA_END: u32 = 41;
// Bound headless profiling to one outstanding picture.
const G_WAIT_PREVIOUS: u32 = 42;
const G_SHADOW_MS: u32 = 0;
const G_CULL_MS: u32 = 1;
const G_SCENE_MS: u32 = 2;
const G_POST_MS: u32 = 3;
const G_OVERLAY_MS: u32 = 4;
const G_TOTAL_MS: u32 = 5;
// The first six entries also serve the fixed DevtoolsFrame lanes.
// Extra pass timings travel only between the player and its GPU device.
const G_VOLUME_MS: u32 = 6;
const G_PROBE_TRACE_MS: u32 = 7;
const G_PROBE_BLEND_MS: u32 = 8;
const G_PROBE_BORDERS_MS: u32 = 9;
const G_PROBE_RELOCATE_MS: u32 = 10;
const G_PROBE_PACK_MS: u32 = 11;
const G_SUBSURFACE_MS: u32 = 12;
const G_OPAQUE_MS: u32 = 13;
// Optional subdivisions of scene time. Keep the public frame lanes unchanged.
const G_REFLECTIONS_MS: u32 = 14;
const G_VELOCITY_MS: u32 = 15;
const G_DIRECT_MS: u32 = 16;
const G_GEOMETRY_MS: u32 = 17;
const G_DEPTH_MS: u32 = 18;
const G_DECALS_MS: u32 = 19;
const G_RAY_TRACE_MS: u32 = 20;
const G_RESERVOIRS_MS: u32 = 21;
const G_DENOISE_MS: u32 = 22;
const G_COMPOSITE_MS: u32 = 23;
const G_TRANSPARENT_MS: u32 = 24;
const G_OUTLINE_MS: u32 = 25;
const G_TIME_COUNT: i64 = 26;

const G_R8: u32 = 1;
const G_R8UINT: u32 = 3;
const G_R16F: u32 = 9;
const G_RG8: u32 = 10;
const G_R32F: u32 = 14;
const G_R32UINT: u32 = 15;
const G_RG16F: u32 = 21;
const G_RGBA8: u32 = 22;
const G_RGB10A2: u32 = 30;
const G_SRGBA8: u32 = 23;
// Also allow an sRGB sampling or attachment view on the same storage.
const G_SRGB_VIEW: u32 = 0x80000000;
const G_RGBA16F: u32 = 40;
const G_RGBA32F: u32 = 41;
const G_STENCIL: u32 = 44;
const G_DEPTH24: u32 = 46;
const G_DEPTH_STENCIL: u32 = 47;
const G_DEPTH: u32 = 48;
const G_BC7: u32 = 62;
const G_ETC2: u32 = 68;
const G_ASTC4: u32 = 74;
// RGBA8, BC7, ETC2 RGBA8 and ASTC 4x4 use adjacent linear/sRGB
// format numbers in the WebGPU headers and the device packet.
fn g_srgb_format(format: u32) -> u32 {
    return (format & ~G_SRGB_VIEW)+1;
}
const G_TEX_READ: u32 = 1;
const G_TEX_UPLOAD: u32 = 2;
const G_TEX_SAMPLE: u32 = 4;
const G_TEX_STORAGE: u32 = 8;
const G_TEX_DRAW: u32 = 16;
const G_BUF_COPY_SRC: u32 = 4;
const G_BUF_INDEX: u32 = 16;
const G_BUF_VERTEX: u32 = 32;
const G_BUF_UNIFORM: u32 = 64;
const G_BUF_STORAGE: u32 = 128;
const G_BUF_INDIRECT: u32 = 256;
const G_BUF_BLAS: u32 = 1024;
const G_VS: u32 = 1;
const G_FS: u32 = 2;
const G_CS: u32 = 4;
const G_BIND_UNIFORM: u32 = 1;
const G_BIND_STORAGE: u32 = 2;
const G_BIND_MUTABLE: u32 = 3;
const G_BIND_SAMPLER: u32 = 4;
const G_BIND_COMPARE: u32 = 5;
const G_BIND_NEAREST: u32 = 6;
const G_BIND_IMAGE: u32 = 7;
const G_BIND_DEPTH: u32 = 8;
const G_BIND_FLOAT: u32 = 9;
const G_BIND_WRITE: u32 = 10;
const G_BIND_UINT: u32 = 11;
const G_BIND_TLAS: u32 = 12;
const G_D2: u32 = 2;
const G_ARRAY: u32 = 3;
const G_CUBE: u32 = 4;
const G_CUBES: u32 = 5;
const G_D3: u32 = 6;
const G_REPLACE: u32 = 0;
const G_ALPHA: u32 = 1;
const G_PREMULTIPLIED: u32 = 2;
const G_ADD: u32 = 3;
const G_LESS: u32 = 2;
const G_LEQUAL: u32 = 4;
const G_GREATER: u32 = 5;
const G_GEQUAL: u32 = 7;
const G_ALWAYS: u32 = 8;
// The low byte carries the depth comparison. The next byte, when nonzero,
// selects stencil bits to test for equality without modifying the stencil.
const G_STENCIL_SHIFT: u32 = 8;
const G_READ_ONLY: u32 = 3;
const G_CULL_FRONT: u32 = 2;
const G_CULL_NONE: u32 = 1;
const G_CULL_BACK: u32 = 3;
const G_UINT16X4: u32 = 15;
const G_FLOAT: u32 = 28;
const G_FLOAT2: u32 = 29;
const G_FLOAT3: u32 = 30;
const G_FLOAT4: u32 = 31;
// Mesh coverage lives in alpha. The clear has alpha 1, an opaque
// surface writes zero, and transparent draws preserve it.
const G_OPAQUE: u32 = 4;
const G_TRANSLUCENT: u32 = 5;
const G_CONSTANT: u32 = 6;
const G_MULTIPLY: u32 = 7;
const G_REVEAL: u32 = 8;
