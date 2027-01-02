# Gather

Gather is a small Goose guest for Pen's pointer-based Wasm ABI. Move with
the arrow keys or WASD. The optional Sticky mod changes steering.

From the Pen checkout, build with goosew and Binaryen, then try a replayable
headless run.

```sh
bash pen-goose/build.sh
python3 examples/gather/build.py dist/gather
pen-goose/out/pen run --headless --game dist/gather --frames 10
pen-goose/out/pen run --headless --game dist/gather --mod dist/gather/sticky.wasm --script 'key=ArrowRight wait=50 shot=sticky quit'
```

`arena.goose` owns the ABI buffers. `game.goose` exchanges input, render packets
and saved state. `sticky.goose` implements the mod. The build script lowers the
Wasm32 address intrinsic and abort import and names the ABI exports. Set
`GOOSEW_BIN` to select a compiler explicitly.
