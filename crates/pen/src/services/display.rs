//! Native window settings. Monitor handles and mode changes stay on the
//! event-loop thread. Recordings see only the ordinary service events.
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;

use pen_protocol::{boundary::whole, platform_op, service};
use winit::dpi::PhysicalSize;
use winit::raw_window_handle::{HasWindowHandle, RawWindowHandle};
use winit::window::{Fullscreen, Window};

use super::{Answer, Request, Service};
use crate::input::Input;

pub struct Display {
    window: Arc<Window>,
    path: PathBuf,
    pending: Option<[u32; 3]>,
    wayland: bool,
}

impl Display {
    pub fn new(window: Arc<Window>, path: PathBuf, restore: bool) -> Self {
        let wayland = window.window_handle().is_ok_and(|handle| matches!(handle.as_raw(), RawWindowHandle::Wayland(_)));
        let pending =
            restore.then(|| std::fs::read(&path).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok())).flatten();
        let mut display = Self { window, path, pending, wayland };
        display.apply_pending();
        display
    }

    // Wayland assigns the monitor after the first buffer is presented.
    // Leaving fullscreen also requires a configure before we can resize.
    fn apply_pending(&mut self) {
        if self.pending.is_some()
            && self.window.current_monitor().is_some()
            && self.window.fullscreen().is_none()
            && let Some(settings) = self.pending.take()
        {
            self.apply(settings);
        }
    }

    fn query(&self) -> Answer {
        let window = &self.window;
        let size = window.inner_size();
        let Some(monitor) = window.current_monitor() else { return Answer::unavailable() };
        let mode = if window.fullscreen().is_some() {
            2.
        } else if window.is_decorated() {
            0.
        } else {
            1.
        };
        let mut result = Answer::ok(mode);
        result.values = vec![size.width as f32, size.height as f32, 0.];
        let bounds = monitor.size();
        let mut choices = BTreeMap::new();
        for (x, y) in [
            (800, 600),
            (960, 540),
            (960, 640),
            (1024, 768),
            (1280, 720),
            (1280, 800),
            (1366, 768),
            (1440, 900),
            (1600, 900),
            (1680, 1050),
            (1920, 1080),
            (1920, 1200),
            (2560, 1440),
            (2560, 1600),
            (3440, 1440),
            (3840, 2160),
            (size.width, size.height),
        ] {
            if x <= bounds.width && y <= bounds.height {
                choices.insert((x, y), 0.);
            }
        }
        choices.insert((bounds.width, bounds.height), 1.);
        // Wayland ignores exclusive mode switches. Only the desktop size
        // is usable for compositor fullscreen.
        if !self.wayland {
            for video in monitor.video_modes() {
                let s = video.size();
                if s.width >= 640 && s.height >= 480 {
                    choices.insert((s.width, s.height), 1.);
                }
            }
        }
        for ((x, y), full) in choices {
            result.values.extend([x as f32, y as f32, full]);
        }
        result
    }

    fn apply(&mut self, [mode, x, y]: [u32; 3]) -> bool {
        let window = &self.window;
        let Some(monitor) = window.current_monitor() else { return false };
        let size = PhysicalSize::new(x, y);
        let bounds = monitor.size();
        match mode {
            0 | 1 if x >= 320 && y >= 240 && x <= bounds.width && y <= bounds.height => {
                if window.fullscreen().is_some() {
                    window.set_fullscreen(None);
                    if self.wayland {
                        self.pending = Some([mode, x, y]);
                        return true;
                    }
                }
                window.set_decorations(mode == 0);
                let _ = window.request_inner_size(size);
                if mode == 1 {
                    let mut pos = monitor.position();
                    pos.x += ((bounds.width - x) / 2).cast_signed();
                    pos.y += ((bounds.height - y) / 2).cast_signed();
                    window.set_outer_position(pos);
                }
            }
            2 if self.wayland => {
                if size != bounds {
                    return false;
                }
                window.set_fullscreen(Some(Fullscreen::Borderless(Some(monitor))));
            }
            2 => {
                let video =
                    monitor.video_modes().filter(|v| v.size() == size).max_by_key(|v| v.refresh_rate_millihertz());
                let full = match video {
                    Some(v) => Fullscreen::Exclusive(v),
                    None if size == bounds => Fullscreen::Borderless(Some(monitor)),
                    None => return false,
                };
                window.set_fullscreen(Some(full));
            }
            _ => return false,
        }
        true
    }
}

impl Service<Input> for Display {
    fn code(&self) -> u32 {
        service::PLATFORM
    }

    fn frame(&mut self, _input: &mut Input) {
        self.apply_pending();
    }

    fn call(&mut self, request: &Request) -> Option<Answer> {
        match request.operation {
            platform_op::DISPLAY_QUERY => Some(self.query()),
            platform_op::DISPLAY_APPLY => {
                let [Some(mode), Some(x), Some(y), _] = request.numbers.map(whole) else {
                    return Some(Answer::failed());
                };
                let settings = [mode, x, y];
                if !self.apply(settings) {
                    return Some(Answer::failed());
                }
                if let Some(parent) = self.path.parent()
                    && let Err(error) = std::fs::create_dir_all(parent)
                        .and_then(|()| std::fs::write(&self.path, format!("[{mode},{x},{y}]")))
                {
                    eprintln!("{}: {error}", self.path.display());
                }
                Some(Answer::ok(mode as f32))
            }
            _ => Service::<Input>::call(&mut super::platform::platform(), request),
        }
    }
}
