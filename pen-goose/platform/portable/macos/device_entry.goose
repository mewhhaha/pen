import player_stamp;

extern "@executable_path/SDL2" {
    fn SDL_SetMainReady();
}
fn prepare_device() {
    display_build();
    SDL_SetMainReady();
}
