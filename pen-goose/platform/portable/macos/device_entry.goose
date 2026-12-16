import player_stamp;

extern "@executable_path/SDL2" {
    fn SDL_SetMainReady();
}
fn prepare_worker() {
    display_build();
}

fn prepare_device() {
    prepare_worker();
    SDL_SetMainReady();
}

const WINDOW_ACCESS: bool = true;
