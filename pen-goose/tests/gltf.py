"""Asset and prefab interchange using the CLI and an optional Rust oracle."""
import base64
import json
from pathlib import Path
import struct
import subprocess
import zlib

from images import png


def check_scene_import(tmp, glb, pen, reference):
    folder = Path(tmp) / "scene import"
    folder.mkdir()
    raw = Path(glb).read_bytes()
    size, = struct.unpack_from("<I", raw, 12)
    model = json.loads(raw[20:20+size])
    buf = raw[28+size:]
    model["buffers"][0]["uri"] = "geometry%20data.bin"
    (folder / "geometry data.bin").write_bytes(buf)
    # A second buffer has normalized UVs with stride and nonzero offset.
    uv = bytes((0, 0, 0, 0, 255, 0, 0, 0, 0, 255))
    model["buffers"].append(dict(byteLength=len(uv), uri="data:application/octet-stream;base64," +
                                 base64.b64encode(uv).decode()))
    model["bufferViews"].append(dict(buffer=1, byteLength=len(uv), byteStride=4))
    model["accessors"].append(dict(bufferView=2, componentType=5121, count=3, type="VEC2", normalized=True))
    primitive = model["meshes"][0]["primitives"][0]
    primitive["attributes"]["TEXCOORD_0"] = 2
    primitive["material"] = 0
    image = png(1, 1, 8, 6, b"\0\xff\x11\xff\xff")
    model["images"] = [dict(uri="data:image/png;base64," + base64.b64encode(image).decode())]
    model["textures"] = [dict(source=0)]
    model["materials"][0]["pbrMetallicRoughness"]["baseColorTexture"] = dict(index=0)
    model.update(scene=0, scenes=[dict(nodes=[2, 4, 6, 7])], nodes=[
        dict(mesh=0, name="tile_LOD0", translation=[1, 2, -3]), dict(mesh=0, name="tile_LOD1"),
        dict(name="room", scale=[2, 3, 4], children=[1, 0, 3, 5], translation=[3, 0, 1]),
        dict(mesh=0, name="shelf-col"),
        dict(camera=0, name="view", extensions={"KHR_lights_punctual": {"light": 0}}),
        dict(name="rail-convcol", mesh=0), dict(name="step-colonly", mesh=0),
        dict(mesh=0, matrix=[-1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 4, 0, 0, 1])],
        cameras=[dict(type="perspective", perspective=dict(yfov=1, znear=0.1))],
        extensions={"KHR_lights_punctual": dict(lights=[dict(type="spot", spot=dict(outerConeAngle=0.4))])})
    source = folder / "room.gltf"

    def invoke(tool=pen, output="assets", success=True):
        source.write_text(json.dumps(model))
        result = subprocess.run([tool, "import-scene", "room.gltf", "--out", output, "--scale", "2",
                                 "--name", "hall", "--shader", "walls.wgsl"], cwd=folder,
                                capture_output=True, text=True)
        assert (result.returncode == 0) == success, result

    invoke()
    assets = folder / "assets"
    nodes = json.loads((assets / "hall.scene.json").read_text())["nodes"]
    assert [n["name"] for n in nodes] == ["room", "shelf", "rail", "view", "step", "node_7", "tile"]
    assert nodes[0]["transform"]["scale"] == [4, 6, 8]
    assert nodes[1]["collider"]["shape"] == "tri_mesh" and nodes[1]["parent"] == 0
    assert nodes[2]["collider"]["points"][1] == [1, 0, 0]
    assert nodes[3]["camera"]["far"] == 500 and nodes[3]["light"]["outer_cone"] == 0.4
    assert nodes[4]["collider"]["half_extents"] == [0.5, 0.5, 0.01] and "meshes" not in nodes[4]
    assert [v["screen_threshold"] for v in nodes[6]["meshes"][0]["lods"]] == [1, 0.5]
    mesh = json.loads((assets / "hall_tile_LOD0.mesh.json").read_text())
    assert mesh["positions"] == [5, 6, -11, 7, 6, -11, 5, 9, -11]
    assert mesh["uvs"] == [0, 0, 1, 0, 0, 1]
    assert json.loads((assets / "hall_mesh0.mesh.json").read_text())["indices"] == [0, 2, 1]
    assert (assets / "hall_image0.png").read_bytes() == image
    if reference:
        # Rust's separate collider pass re-opens the URI literally.
        (folder / "geometry%20data.bin").write_bytes(buf)
        invoke(reference, "rust")
        original = folder / "rust"
        assert sorted(f.name for f in original.iterdir()) == sorted(f.name for f in assets.iterdir())
        for file in original.glob("*.json"):
            actual = json.loads((assets / file.name).read_text())
            assert actual == json.loads(file.read_text()), (file.name, actual)
    before = {f.name: f.stat().st_mtime_ns for f in assets.iterdir()}
    invoke()
    model["nodes"][2]["children"].append(2)
    invoke(success=False)
    model["nodes"][2]["children"].pop()
    model["accessors"][0]["count"] += 1
    invoke(success=False)
    model["accessors"][0]["count"] -= 1
    assert before == {f.name: f.stat().st_mtime_ns for f in assets.iterdir()}
    (assets / "hall_personal.txt").write_text("preserve")
    model["scenes"][0]["nodes"] = [7]
    invoke()
    assert (assets / "hall.mesh.json").is_file() and not (assets / "hall_tile_LOD0.mesh.json").exists()
    assert (assets / "hall_personal.txt").read_text() == "preserve"
    print("[PASS] scene import, strided UVs, lights, LODs, collider geometry, mirroring and re-import cleanup")

    # A mesh and a separate skeleton share the same clip. The rig must
    # retain ancestors and map sparse node indices to dense skeleton IDs.
    data = bytearray()

    def add(kind, code, fmt, values):
        data.extend(bytes(-len(data) % 4))
        content = b"".join(struct.pack("<" + fmt, *v) for v in values)
        model["bufferViews"].append(dict(buffer=2, byteOffset=len(data), byteLength=len(content)))
        model["accessors"].append(dict(bufferView=len(model["bufferViews"])-1, componentType=code,
                                       count=len(values), type=kind))
        data.extend(content)
        return len(model["accessors"])-1

    attrs = primitive["attributes"]
    attrs["JOINTS_0"] = add("VEC4", 5121, "4B", [(0, 1, 0, 0)] * 3)
    attrs["WEIGHTS_0"] = add("VEC4", 5126, "4f", [(0, 0, 0, 0), (2, 2, 0, 0), (0, 1, 0, 0)])
    identity = [float(i % 5 == 0) for i in range(16)]
    inverse = identity.copy()
    inverse[13] = -1
    binds = add("MAT4", 5126, "16f", [identity, inverse])
    times = add("SCALAR", 5126, "f", [(0,), (1,)])
    vectors = add("VEC3", 5126, "3f", [(0, 0, 0), (0, 1, 0)])
    weights = add("SCALAR", 5126, "f", [(0,), (0,), (1,), (1,), (1,), (0,)])
    primitive["targets"] = [{"POSITION": 0}]
    model["buffers"].append(dict(byteLength=len(data), uri="data:application/octet-stream;base64," +
                                 base64.b64encode(data).decode()))
    model.update(nodes=[dict(mesh=0, skin=0, name="subject", translation=[0, 5, 0]),
                        dict(name="tip", translation=[0, 1, 0]), dict(name="root", children=[1])],
                 skins=[dict(joints=[2, 1], inverseBindMatrices=binds)], scenes=[dict(nodes=[0, 2])],
                 animations=[dict(name="rise", channels=[
                     dict(sampler=0, target=dict(node=1, path="translation")),
                     dict(sampler=1, target=dict(node=0, path="weights"))], samplers=[
                         dict(input=times, output=vectors, interpolation="STEP"),
                         dict(input=times, output=weights, interpolation="CUBICSPLINE")])])

    def rig():
        invoke(output="animated")
        directory = folder / "animated"
        if reference:
            invoke(reference, "animated-rust")
            for file in (folder / "animated-rust").glob("*.json"):
                actual = json.loads((directory / file.name).read_text())
                expected = json.loads(file.read_text())
                assert actual == expected, (file.name, actual, expected)
        return json.loads((directory / "hall.mesh.json").read_text())

    mesh = rig()
    assert mesh["positions"][1] == 0 and mesh["weights"][:8] == [1, 0, 0, 0, 0.5, 0.5, 0, 0]
    assert mesh["skin"][1] == dict(node=2, inverseBind=inverse)
    assert mesh["skeleton"][2]["parent"] == 1
    assert [(c["node"], c["interpolation"]) for c in mesh["clips"][0]["channels"]] == [(2, "step"), (0, "cubic")]
    def bake(tool, output, rate, success=True):
        result = subprocess.run([tool, "gltf", source.name, "--out", output, "--vat", str(rate),
                                 "--vat-shader", "motion.wgsl"], cwd=folder, capture_output=True, text=True)
        assert (result.returncode == 0) == success, result

    def texels(directory):
        data = (folder / directory / "room_vat.gtex").read_bytes()
        assert data[:8] == b"GTEX" + bytes([2, 4, 5, 1])
        width, height, size = struct.unpack_from("<3I", data, 8)
        pixels = zlib.decompress(data[20:])
        assert len(data) == 20+size and len(pixels) == width*height*4
        return pixels

    bake(pen, "baked", 30)
    pixels = texels("baked")
    assert struct.unpack_from("<4sII", pixels) == (b"VAT1", 3, 1)
    assert struct.unpack_from("<IIf", pixels, 36) == (0, 30, 1.0)
    baked = folder / "baked"
    assert json.loads((baked / "room_vat.material.json").read_text())["layerTexture"] == "room_vat.gtex"
    if reference:
        bake(reference, "baked-rust", 30)
        assert texels("baked-rust") == pixels
        for file in (folder / "baked-rust").glob("*.json"):
            assert json.loads((baked / file.name).read_text()) == json.loads(file.read_text())
        assert (baked / "motion.wgsl").read_bytes() == (folder / "baked-rust" / "motion.wgsl").read_bytes()
    (baked / "motion.wgsl").write_text("// custom shader")
    bake(pen, "baked", 0, success=False)
    bake(pen, "baked", 1e9, success=False)
    assert texels("baked") == pixels
    bake(pen, "baked", 60)
    assert (baked / "motion.wgsl").read_text() == "// custom shader"
    assert struct.unpack_from("<IIf", texels("baked"), 36) == (0, 60, 1.0)
    print("[PASS] VAT1 animation pixels, clip layout, custom shader and oversized bake rejection")
    model["skins"][0]["joints"][0] = 50
    invoke(output="animated", success=False)
    assert json.loads((folder / "animated" / "hall.mesh.json").read_text()) == mesh
    model["skins"][0]["joints"][0] = 2
    del model["nodes"][0]["skin"]
    mesh = rig()
    assert len(mesh["skin"]) == 1 and len(mesh["clips"][0]["channels"]) == 1
    assert mesh["clips"][0]["channels"][0]["path"] == "weights"
    print("[PASS] skin, inverse binds, normalized weights, skeleton order, step and cubic morph animation")

    # A translated, instanced mesh stores local positions, matrices in
    # world space, and one bound enclosing both copies.
    del model["animations"], model["skins"], primitive["targets"]
    del attrs["JOINTS_0"], attrs["WEIGHTS_0"]
    model["nodes"][0]["extensions"] = {"EXT_mesh_gpu_instancing": {"attributes": {"TRANSLATION": vectors}}}
    model["extensionsRequired"] = ["EXT_mesh_gpu_instancing", "KHR_materials_clearcoat"]
    model["extensionsUsed"] = list(model["extensionsRequired"])
    material = model["materials"][0]
    material["extensions"] = {"KHR_materials_clearcoat": dict(clearcoatFactor=0.25, clearcoatTexture=dict(index=0))}
    second = png(2, 1, 8, 6, b"\0\x00\x02\x03\x10\x00\x04\x05\x11")
    model["images"].append(dict(uri="data:image/png;base64," + base64.b64encode(second).decode()))
    model["textures"].append(dict(source=1))
    material["occlusionTexture"] = dict(index=0)
    material["pbrMetallicRoughness"]["metallicRoughnessTexture"] = dict(index=1)
    mesh = rig()
    assert mesh["positions"][1] == 0
    instances = mesh["instances"]
    assert instances["min"] == [0, 5, 0] and instances["max"] == [1, 7, 0]
    assert instances["data"][13::20] == [5, 6]
    directory = folder / "animated"
    exported = json.loads(next(directory.glob("*.material.json")).read_text())
    assert exported["surface"] == {"clearcoat": 0.25, "clearcoatTexture": "hall_image0.png"}
    orm = (directory / exported["ormTexture"]).read_bytes()
    assert zlib.decompress(orm[41:41+int.from_bytes(orm[33:37], "big")]) == b"\0\xff\x02\x03\xff\xff\x04\x05\xff"
    model["extensionsRequired"].append("VENDOR_unsupported")
    invoke(output="animated", success=False)
    print("[PASS] instance matrices and bounds, clearcoat, packed ORM, required extensions")

    # A strip with interleaved faces exercises both the cache scores and
    # the fallback scan between disconnected components.
    del model["extensionsRequired"], model["extensionsUsed"], model["nodes"][0]["extensions"]
    points = [(x, y, 0) for x in range(24) for y in range(2)]
    triangles = [(i, i+2, i+1) if i % 2 == 0 else (i, i+1, i+2)
                 for i in range(len(points)-2) if i not in (22, 23)]
    order = triangles[::2] + triangles[1::2]
    position = add("VEC3", 5126, "3f", points)
    model["accessors"][position].update(min=[0, 0, 0], max=[23, 1, 0])
    faces = add("SCALAR", 5123, "H", [(n,) for face in order for n in face])
    primitive.update(attributes=dict(POSITION=position), indices=faces)
    model["buffers"][2].update(byteLength=len(data), uri="data:application/octet-stream;base64," +
                               base64.b64encode(data).decode())
    indices = rig()["indices"]
    reordered = list(zip(*[iter(indices)]*3))
    assert sorted(reordered) == sorted(triangles)
    assert sum(abs(a[0]-b[0]) == 1 for a, b in zip(reordered, reordered[1:])) >= 40
    print("[PASS] vertex cache ordering and winding across disconnected strips")

    # A mirrored UV seam splits both common vertices. Skin weights and
    # morph offsets must still refer to the same corners after the split.
    position = add("VEC3", 5126, "3f", [(0, 0, 0), (1, 0, 0), (0, 1, 0), (1, 1, 0)])
    model["accessors"][position].update(min=[0, 0, 0], max=[1, 1, 0])
    model["nodes"][0]["skin"] = 0
    model["skins"] = [dict(joints=[2, 1], inverseBindMatrices=binds)]
    material["normalTexture"] = dict(index=0)
    uv = add("VEC2", 5126, "2f", [(0, 0), (1, 0), (0, 1), (0, 0)])
    joints = add("VEC4", 5121, "4B", [(0, 1, 0, 0)] * 4)
    weights = add("VEC4", 5126, "4f", [(0, 1, 0, 0), (1, 0, 0, 0), (0.25, 0.75, 0, 0), (1, 0, 0, 0)])
    colors = add("VEC3", 5126, "3f", [(0, 0, 1), (0, 1, 0), (1, 0, 0), (1, 1, 1)])
    faces = add("SCALAR", 5123, "H", [(n,) for n in [0, 1, 2, 1, 3, 2]])
    primitive.update(attributes=dict(POSITION=position, TEXCOORD_0=uv, TEXCOORD_1=uv, COLOR_0=colors,
                                     JOINTS_0=joints, WEIGHTS_0=weights),
                     indices=faces, targets=[dict(POSITION=position)])

    def refresh():
        model["buffers"][2].update(byteLength=len(data), uri="data:application/octet-stream;base64," +
                                   base64.b64encode(data).decode())

    refresh()
    mesh = rig()
    assert mesh["indices"] == [0, 1, 2, 4, 3, 5]
    assert mesh["tangents"][3::4] == [-1, -1, -1, 1, 1, 1]
    for key, width in [("positions", 3), ("normals", 3), ("uvs", 2), ("uvs1", 2),
                       ("colors", 4), ("joints", 4), ("weights", 4)]:
        assert mesh[key][4*width:] == mesh[key][width:3*width], key
    assert mesh["morphs"][0]["positions"] == mesh["positions"]
    print("[PASS] mirrored tangent seams preserve skin, morph, UV and color attributes")

    # A sparse morph needs no dense backing store. Reuse those overrides
    # on a dense attribute too, then reject an out-of-range sparse index.
    at = add("SCALAR", 5121, "B", [(1,), (2,)])
    values = add("VEC3", 5126, "3f", [(0, 0, 1), (0, 0, -1)])
    sparse = dict(count=2,
                  indices=dict(componentType=5121, bufferView=model["accessors"][at]["bufferView"]),
                  values=dict(bufferView=model["accessors"][values]["bufferView"]))
    morph = dict(count=4, type="VEC3", componentType=5126, sparse=sparse)
    primitive["targets"] = [dict(POSITION=len(model["accessors"]))]
    model["accessors"].append(morph)
    refresh()
    mesh = rig()
    assert mesh["morphs"][0]["positions"][2::3] == [0, 1, -1, 0, 1, -1]
    morph.update(bufferView=model["accessors"][position]["bufferView"])
    mesh = rig()
    assert mesh["morphs"][0]["positions"][9:12] == [1, 1, 0]
    offset = model["bufferViews"][sparse["indices"]["bufferView"]]["byteOffset"]
    for invalid in [1, 4]:
        data[offset+1] = invalid
        refresh()
        invoke(output="animated", success=False)
    print("[PASS] sparse glTF overrides on zero and dense bases, invalid sparse indices rejected")
