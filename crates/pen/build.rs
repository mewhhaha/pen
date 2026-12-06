use std::path::{Path, PathBuf};

fn main() {
    // Packaged builds ship Steam's library beside the executable.
    if std::env::var_os("CARGO_FEATURE_STEAM").is_some() {
        match std::env::var("CARGO_CFG_TARGET_OS").as_deref() {
            Ok("linux") => println!("cargo:rustc-link-arg-bins=-Wl,-rpath,$ORIGIN"),
            Ok("macos") => println!("cargo:rustc-link-arg-bins=-Wl,-rpath,@executable_path"),
            _ => {}
        }
    }
    println!("cargo:rustc-env=PEN_RUNTIME_COMPATIBILITY={}", compatibility());
}

/// What a game.cwasm must have been precompiled by for this runtime to load
/// it: wasmtime's version (which its serialized modules must match) and a
/// hash of what configures its engine, squid-host and the workspace's
/// wasmtime features. Any change to squid-host or the ABI manifest parser
/// counts, which is cautious: a player built before it may run a guest
/// differently too, or refuse its ABI version. The packed mesh codec also
/// counts, as does compiled-game storage: a player must be able to read
/// the files this packager writes.
fn compatibility() -> String {
    let manifest = PathBuf::from(std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"));
    let workspace = manifest.join("../..");
    let host = manifest.join("../squid-host");
    let abi = manifest.join("../pen-runtime/src/abi.rs");
    let packed_mesh = manifest.join("../pen-render/src/asset_store/packed.rs");
    let mesh_layout = manifest.join("../pen-render/src/asset_store/layout.rs");
    let compiled = manifest.join("src/compiled.rs");
    let texture = manifest.join("../pen-render/src/packed_texture.rs");
    let texture_recipe = manifest.join("../pen-render/src/texture_recipe.rs");
    let sound_recipe = manifest.join("../pen-runtime/src/sound_recipe.rs");
    let instance_recipe = manifest.join("../pen-render/src/asset_store/recipe.rs");
    let simulation = manifest.join("../pen-runtime/src/simulation/mod.rs");
    for path in [
        workspace.join("Cargo.lock"),
        workspace.join("Cargo.toml"),
        host.clone(),
        abi.clone(),
        packed_mesh.clone(),
        mesh_layout.clone(),
        compiled.clone(),
        texture.clone(),
        texture_recipe.clone(),
        sound_recipe.clone(),
        instance_recipe.clone(),
        simulation.clone(),
    ] {
        println!("cargo:rerun-if-changed={}", path.display());
    }
    println!("cargo:rerun-if-changed=build.rs");
    let lock = std::fs::read_to_string(workspace.join("Cargo.lock")).unwrap_or_default();
    let wasmtime = lock
        .split("[[package]]")
        .find(|package| package.lines().any(|line| line.trim() == "name = \"wasmtime\""))
        .and_then(|package| package.lines().find_map(|line| line.trim().strip_prefix("version = ")))
        .map_or_else(|| "unknown".to_owned(), |version| version.trim_matches('"').to_owned());
    let mut hash = Fnv::default();
    let members = std::fs::read_to_string(workspace.join("Cargo.toml")).unwrap_or_default();
    for line in members.lines().filter(|line| line.trim_start().starts_with("wasmtime")) {
        hash.write(line.as_bytes());
    }
    let mut files = Vec::new();
    collect(&host, &mut files);
    files.sort();
    // The same mark on every system that builds the same source: paths
    // with `/`, and text without the `\r` a Windows checkout may add.
    for file in files {
        let relative = file.strip_prefix(&host).unwrap_or(&file);
        let parts: Vec<_> = relative.components().map(|part| part.as_os_str().to_string_lossy()).collect();
        hash.write(parts.join("/").as_bytes());
        hash.write(&unix_lines(&std::fs::read(&file).unwrap_or_default()));
    }
    hash.write(&unix_lines(&std::fs::read(&abi).unwrap_or_default()));
    hash.write(&unix_lines(&std::fs::read(&packed_mesh).expect("packed mesh codec exists")));
    hash.write(&unix_lines(&std::fs::read(&mesh_layout).expect("mesh layout exists")));
    hash.write(&unix_lines(&std::fs::read(&compiled).expect("compiled game codec exists")));
    for file in [texture, texture_recipe, sound_recipe, instance_recipe, simulation] {
        hash.write(&unix_lines(&std::fs::read(file).expect("asset decoder exists")));
    }
    format!("wasmtime {wasmtime}, engine {:016x}", hash.0)
}

/// `bytes` with each `\r\n` as `\n`.
fn unix_lines(bytes: &[u8]) -> Vec<u8> {
    let mut lines = Vec::with_capacity(bytes.len());
    for (at, &byte) in bytes.iter().enumerate() {
        if byte != b'\r' || bytes.get(at + 1) != Some(&b'\n') {
            lines.push(byte);
        }
    }
    lines
}

/// Every file under `directory` but build output.
fn collect(directory: &Path, files: &mut Vec<PathBuf>) {
    let Ok(entries) = std::fs::read_dir(directory) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            if entry.file_name() != "target" {
                collect(&path, files);
            }
        } else {
            files.push(path);
        }
    }
}

/// FNV-1a, 64 bits: build scripts have no hashing crate to hand.
struct Fnv(u64);

impl Default for Fnv {
    fn default() -> Fnv {
        Fnv(0xcbf2_9ce4_8422_2325)
    }
}

impl Fnv {
    fn write(&mut self, bytes: &[u8]) {
        for &byte in bytes {
            self.0 = (self.0 ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3);
        }
        // A separator, so that moving bytes between writes changes the hash.
        self.0 = (self.0 ^ 0xff).wrapping_mul(0x0100_0000_01b3);
    }
}
