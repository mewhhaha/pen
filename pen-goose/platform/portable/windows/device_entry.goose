import player_stamp;

extern "SDL2.dll" {
    fn SDL_SetMainReady();
}
extern "ucrtbase.dll" {
    fn binary_mode(fd:i32, mode:i32) -> i32 = "_setmode";
}

fn prepare_device() {
    display_build();
    // All input and output use the binary device protocol, including LF
    // and the DOS end-of-file character in pixel and audio data.
    let _=binary_mode(0,0x8000);
    let _=binary_mode(1,0x8000);
    SDL_SetMainReady();
}
