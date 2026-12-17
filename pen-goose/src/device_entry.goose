// The Linux launcher already supplies binary pipes and prepares SDL.
// Cross builds select the corresponding platform entry point.
fn prepare_device() {}
fn prepare_worker() {}

const WINDOW_ACCESS: bool = false;
