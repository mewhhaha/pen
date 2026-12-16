import device_entry;
import window;
import window_modes;
import steam_device;
import binary;
import window_wire;
import os;
import gpu_loop;
import gpu_native;

extern "libSDL2-2.0.so.0" {
    fn sdl_version(version: u8&) = "SDL_GetVersion";
    fn SDL_Metal_CreateView(window: u64) -> u64;
    fn SDL_Metal_GetLayer(view: u64) -> u64;
    fn SDL_Metal_DestroyView(view: u64);
    fn upload_mapped(texture: u64, rect: u64, address: u64, pitch: i32) -> i32 = "SDL_UpdateTexture";
}

fn handle_gpu_event(device: GpuDevice&, pixels: u8[>..]&, action: i64, bytes: u8[>..]&,
                    surf: const WindowSurface&, picture: const u8[:]) -> bool {
    if action == WIN_EV_SETUP {
        var wm: u8[72] = [0; 72];
        sdl_version(wm[0]);
        if SDL_GetWindowWMInfo(surf.window,wm[0]) != 0 {
            let sub = binary::u32le(wm,4);
            var disp = binary::u64le(wm,8);
            var handle = binary::u64le(wm,16);
            if sub == 1 {
                // SDL's Win32 union contains HWND, HDC and HINSTANCE.
                handle = disp;
                disp = binary::u64le(wm,24);
            } else if sub == 4 {
                device.metal_view = SDL_Metal_CreateView(surf.window);
                if device.metal_view == 0 { return true; }
                handle = SDL_Metal_GetLayer(device.metal_view);
            }
            gpu_attach_window(device,sub,disp,handle,surf.w as u32,surf.h as u32);
        }
        return true;
    }
    if action == WIN_EV_NEEDS_SDL {
        if device.surface == 0 && device.metal_view != 0 {
            SDL_Metal_DestroyView(device.metal_view);
            device.metal_view = 0;
        }
        return device.surface == 0;
    }
    if action == WIN_EV_GPU {
        return gpu_exchange(device,bytes,pixels);
    }
    if action == WIN_EV_GPU_LOCAL {
        var ok = false;
        // The adapter query precedes the first live frame. Fail the
        // device on a bad submission so the player cannot retry a tick.
        if device.device != 0 && read_exact(bytes,4) {
            let header = binary::u32le(bytes,0);
            if device.surface != 0 {
                // Direct WebGPU swapchain mode: submit without CPU pixel readback.
                // Present on WINDOW_SHOW_LOCAL when the matching audio arrives.
                ok = gpu_receive_present(device,bytes,header,surf.w as u32,surf.h as u32);
            } else {
                // Fallback when Vulkan WSI cannot present on this display.
                var uploaded = false;
                ok = gpu_receive_rows(device,bytes,header) { address,width,height,bpp,pitch =>
                    uploaded = width == surf.w as u32 && height == surf.h as u32 && bpp == 4 &&
                               upload_mapped(surf.texture,0,address,pitch as i32) == 0;
                    uploaded
                };
                ok = ok && uploaded;
            }
        }
        if !ok { write_stderr("WebGPU window submission failed\n"); }
        else if device.marks != 0 || device.encoding != 0 {
            gpu_write_metrics(device);
            flush_stdout();
        }
        return ok;
    }
    if action == WIN_EV_SHOW || action == WIN_EV_SHOW_LOCAL {
        if device.surface == 0 { return false; }
        var win_w: i32 = surf.w;
        var win_h: i32 = surf.h;
        SDL_GetWindowSize(surf.window,win_w,win_h);
        if win_w > 0 && win_h > 0 {
            let ok = if action == WIN_EV_SHOW_LOCAL {
                gpu_surface_present_id(device,surf.w as u32,surf.h as u32,win_w as u32,win_h as u32)
            } else {
                gpu_surface_present_rgba(device,picture,surf.w as u32,surf.h as u32,win_w as u32,win_h as u32)
            };
            if !ok {
                write_stderr("WebGPU surface presentation failed\n");
                exit(1);
            }
        }
        return true;
    }
    if action == WIN_EV_CLOSE {
        // Release the WGPUSurface and device before destroying the native window or Metal layer.
        if device.callbacks != 0 { gpu_device_close(device); }
        if device.metal_view != 0 { SDL_Metal_DestroyView(device.metal_view); }
        return true;
    }
    return false;
}

fn main() {
    prepare_device();
    if arg_count() == 2 {
        var mode: u8[>..] = [];
        arg(1,mode);
        if mode[..] == "--steam-restart" { steam_restart(); return; }
        if mode[..] == "--headless" { gpu_loop(); return; }
    }
    var device = GpuDevice {};
    var pixels: u8[>..] = [];
    window_run(true) { action,bytes,surf,picture =>
        handle_gpu_event(device,pixels,action,bytes,surf,picture)
    };
}
