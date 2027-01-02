"""Integration with a real Squid compiler, including virtual source modules."""
from pathlib import Path
import json
import shutil
import subprocess
import sys
import tempfile

repo = Path(__file__).resolve().parents[2]
pen = Path(sys.argv[1]) if len(sys.argv) > 1 else repo / "pen-goose/out/pen"
squid = (repo.parent / 'squid-lang').resolve()
with tempfile.TemporaryDirectory() as work:
    root = Path(work)
    for folder in ['tools', 'assets', 'raw', 'tests']:
        (root / folder).mkdir()
    for file in ['wgsl_gen.sq', 'csv_gen.sq', 'literals.sq']:
        shutil.copyfile(squid / 'examples/generators' / file, root / 'tools' / file)
    shutil.copyfile(Path(__file__).with_name('generators.sq'), root / 'tests/generated.sq')
    (root / 'assets/salt.wgsl').write_text(
        'struct Parameters { clear: f32, active: bool };\nconst stage_light_slot = 16u;\nconst marker = -1.5;\n')
    (root / 'raw/units.csv').write_text('name,hp,speed\nScout,25,3.5\nTank,100,1.25\n')
    manifest = {
        'plugins': {'squid': {'run': {'squidc': str(squid / 'compiler-goose/build/squidc-goose')},
                              'read': [str(squid / 'std')]}},
        'compiler': {'plugin': 'squid', 'settings': {
            'std': str(squid / 'std'), 'tests': {'entry': 'tests/.fixture.sq'},
            'generators': [
                {'match': 'assets/*.wgsl', 'generator': 'tools/wgsl_gen.sq', 'inputMode': 'text'},
                {'module': 'assets/units.csv', 'input': 'raw/units.csv',
                 'generator': 'tools/csv_gen.sq', 'inputMode': 'text'}]}}}
    (root / 'pen.json').write_text(json.dumps(manifest))
    command = [pen, 'test-squid', '--project', root, '--aot']
    subprocess.run(command, check=True)
    (root / 'raw/units.csv').write_bytes(b'\xff')
    bad = subprocess.run(command, capture_output=True)
    assert bad.returncode != 0 and b'UTF-8' in bad.stderr, bad

    # Keep wire offsets fixed, while allowing schema-defined guest limits.
    schema = json.loads((repo / 'protocol/schema.json').read_text())
    next(row for row in schema['limits'] if row['limit'] == 'MAX_EVENTS')['value'] = 401
    override = root / 'custom.json'
    override.write_text(json.dumps(schema))
    codegen = [pen, 'codegen', '--project', root, '--schema', override]
    subprocess.run(codegen, check=True)
    generated = root / 'pen/protocol.sq'
    content = generated.read_text()
    assert 'const max_events = 401\n' in content
    schema['render']['header']['view']['count'] = 20
    override.write_text(json.dumps(schema))
    bad = subprocess.run(codegen, capture_output=True)
    assert bad.returncode != 0 and b'wire layout' in bad.stderr and generated.read_text() == content
