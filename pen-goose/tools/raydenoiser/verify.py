"""Check Vulkan output against independent RDNN convolutions in NumPy."""

from pathlib import Path
import struct
import tempfile

import numpy as np
import wgpu

from model import CACHE, ROOT, pack, read_model


def reference(layer, data, sources):
    parts = []
    step = np.float32(layer["act_top"] / 127)
    for part in layer["parts"]:
        values, scale = sources[part["from"]]
        h, w, c = values.shape
        if part["mode"] == "pool":
            values = values.reshape(h//2, 2, w//2, 2, c).max(axis=(1, 3))
        elif part["mode"] == "up":
            values = values.repeat(2, 0).repeat(2, 1)
        parts.append(np.clip(np.rint(values * np.float32(scale / step)), -127, 127))

    def tensor(key, dtype):
        start, length = layer[key]
        return np.frombuffer(data[start:start+length], dtype)

    weights = tensor("weights8", "i1").reshape(3, 3, layer["in8"], -1)
    x = np.concatenate(parts, axis=2).astype(np.int32)
    padded = np.pad(x, ((1, 1), (1, 1), (0, 0)))
    total = sum(padded[y:y+x.shape[0], k:k+x.shape[1]] @ weights[y, k]
                for y in range(3) for k in range(3))
    return total.astype("f") * (step*tensor("scales", "<f4")) + tensor("biases", "<f2")


def verify(directory):
    header, data = read_model(CACHE)
    pack(CACHE, directory)
    for name in ("neural_model.goose", "neural_model.bin"):
        if (directory / name).read_bytes() != (ROOT / "src" / name).read_bytes():
            raise ValueError(f"{name} differs from the packed model")
    adapter = wgpu.gpu.request_adapter_sync(power_preference="high-performance")
    assert adapter.info["backend_type"] == "Vulkan", adapter.info
    device = adapter.request_device_sync()
    module = device.create_shader_module(code=(ROOT / "src/neural_conv.wgsl").read_text())
    pipeline = device.create_compute_pipeline(layout="auto", compute={"module": module, "entry_point": "conv"})
    usage = wgpu.BufferUsage

    def buffer(blob, flags=usage.STORAGE):
        return device.create_buffer_with_data(data=blob, usage=flags)

    weights = buffer((directory / "neural_model.bin").read_bytes())
    # Non-square pyramid, including levels smaller than the 8x8 workgroup.
    sample = np.random.default_rng(42).integers(0, 128, (16, 32, 32), dtype=np.int8)
    steps = {}
    for layer in header["layers"]:
        for part in layer["parts"]:
            steps.setdefault(part["from"], np.float32(layer["act_top"]/127))
    tensors = {"input": (sample, steps["input"])}
    buffers = {"input": buffer(sample)}
    offset = 0
    for layer in header["layers"]:
        name = layer["name"]
        expected = reference(layer, data, tensors)
        h, w, _ = expected.shape
        a, b = layer["parts"][0], layer["parts"][-1]
        one, two = a["from"], b["from"]
        mode = {"direct": 0, "pool": 1, "up": 2}
        step = np.float32(layer["act_top"] / 127)
        out = layer["out_padded"] if layer["relu"] else 4
        inv = 1/steps[name] if name in steps else 0
        cfg = struct.pack("<8I4f", w, h, a["padded"]//4, layer["in8"]//4, out//4, offset,
                          mode[a["mode"]], mode[b["mode"]], steps[one]/step, steps[two]/step, inv, 0)
        offset += (9*layer["in8"]+8)*out//16
        result = device.create_buffer(size=h*w*(out if inv else 16), usage=usage.STORAGE | usage.COPY_SRC)
        resources = [buffer(cfg, usage.UNIFORM), weights, buffers[one], buffers[two], result]
        bindings = device.create_bind_group(layout=pipeline.get_bind_group_layout(0), entries=[
            {"binding": i, "resource": {"buffer": resource}} for i, resource in enumerate(resources)])
        commands = device.create_command_encoder()
        compute = commands.begin_compute_pass()
        compute.set_pipeline(pipeline)
        compute.set_bind_group(0, bindings)
        compute.dispatch_workgroups((w+7)//8, (h+7)//8, (out+31)//32)
        compute.end()
        device.queue.submit([commands.finish()])
        raw = device.queue.read_buffer(result)
        if inv:
            actual = np.frombuffer(raw, "i1").reshape(h, w, out)
            quantized = np.clip(np.rint(expected * inv), 0, 127).astype(np.int8)
            # Float32 rounding at a half step can differ by one on the GPU.
            np.testing.assert_allclose(actual, quantized, atol=1, rtol=0, err_msg=name)
            assert np.mean(actual != quantized) < 0.001, name
            tensors[name] = (actual, steps[name])
            buffers[name] = result
        else:
            actual = np.frombuffer(raw, "<f4").reshape(h, w, out)
            np.testing.assert_allclose(actual, expected[:, :, :4], atol=2e-6, rtol=1e-5, err_msg=name)
    print("Verified 16 Vulkan layers against RDNN weights on", adapter.info["device"])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        verify(Path(tmp))
