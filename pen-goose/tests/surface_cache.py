"""Probe the Gaussian cache at a cell edge using real WGSL on wgpu."""

from pathlib import Path
import struct
import wgpu

SOURCE = Path(__file__).resolve().parents[2] / "crates/pen-render/src/shaders/sharc.wgsl"
PROBE = """
@group(0) @binding(4) var<storage, read_write> samples: array<vec4f>;
const up = vec3f(0,1,0);
@compute @workgroup_size(1)
fn deposit() {
    // Adjacent patches, one red and one blue. Saturate the ticket counter.
    for (var i = 0u; i < 300u; i++) {
        sharc_accumulate(vec3f(0.75,0.5,0.5),up,vec3f(1,0,0));
        sharc_accumulate(vec3f(1.25,0.5,0.5),up,vec3f(0,0,1));
    }
}
@compute @workgroup_size(1)
fn query() {
    samples[0] = sharc_query(vec3f(1,0.5,0.5),up);
    samples[1] = sharc_query(vec3f(1,0.92,0.5),up);
    samples[2] = sharc_query(vec3f(1,0.5,0.5),-up);
}
"""


def verify():
    device = wgpu.gpu.request_adapter_sync().request_device_sync()
    module = device.create_shader_module(code=SOURCE.read_text() + PROBE)
    usage = wgpu.BufferUsage
    params = struct.pack("<8f8I", 0, 0, 0, 1, 0.15, 1024, 64, 0, 64, 120, 1, 1, 0, 0, 0, 0)
    buffers = [device.create_buffer_with_data(data=params, usage=usage.UNIFORM)]
    for size in (64*8, 64*28, 64*32, 3*16):
        buffers.append(device.create_buffer(size=size, usage=usage.STORAGE | usage.COPY_SRC))

    def run(name, slots):
        pipe = device.create_compute_pipeline(layout="auto", compute={"module": module, "entry_point": name})
        group = device.create_bind_group(layout=pipe.get_bind_group_layout(0), entries=[
            {"binding": i, "resource": {"buffer": buffers[i]}} for i in slots])
        commands = device.create_command_encoder()
        compute = commands.begin_compute_pass()
        compute.set_pipeline(pipe)
        compute.set_bind_group(0, group)
        compute.dispatch_workgroups(1)
        compute.end()
        device.queue.submit([commands.finish()])

    run("sharc_clear", range(4))
    run("deposit", range(3))
    run("sharc_resolve", range(4))
    run("query", [0, 1, 3, 4])
    result = struct.unpack("<12f", device.queue.read_buffer(buffers[4]))
    assert all(abs(v-e) < 0.01 for v, e in zip(result[:4], [0.5, 0, 0.5, 1])), result
    assert not any(result[4:]), result
    run("sharc_clear", range(4))
    run("query", [0, 1, 3, 4])
    assert not any(device.queue.read_buffer(buffers[4]))
    print("Verified surface blending, plane and backface rejection, and reset")


if __name__ == "__main__":
    verify()
