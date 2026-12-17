// Browser asset work stays in the same Goose invocation. Suspend at
// record boundaries, retaining the decoder and RNG state in the player.
import engine;
import os;

extern fn yield_assets() = "pen_asset_yield";

var asset_resume: i64 = 0;

fn asset_checkpoint() {
    const if WEB_GUEST {
        if clock_ns()-asset_resume >= 6000000 {
            yield_assets();
            asset_resume = clock_ns();
        }
    }
}
