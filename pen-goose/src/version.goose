const PEN_VERSION: const u8[:] = "0.1.8";

// First byte marks whether PEN_BUILD was present at compile time.
fn pen_build() -> const u8[:] { return embed_file("../out/build-label"); }
