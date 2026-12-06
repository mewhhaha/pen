#![cfg_attr(not(feature = "render-ssgi"), allow(dead_code))]
// Screen-Space Global Illumination (SSGI) diffuse bounce pass.
use pen_protocol::Matrix;

use crate::matrix::invert;

const FULLSCREEN: &str = crate::wgsl!("fullscreen.wgsl");

/// World-space bounce march radius, indirect intensity, and depth-hit thickness.
const SSGI_RADIUS: f32 = 3.5;
const SSGI_INTENSITY: f32 = 1.6;
const SSGI_THICKNESS: f32 = 0.75;
const SSGI_MAX_PIXELS: f32 = 96.0;

pub(crate) fn shader(samples: u32, depth_mode: crate::camera_precision::DepthMode) -> String {
    let depth_texture = if samples > 1 { "texture_depth_multisampled_2d" } else { "texture_depth_2d" };
    let empty_cond = match depth_mode {
        crate::camera_precision::DepthMode::ForwardZ => "depth >= 1.0",
        crate::camera_precision::DepthMode::ReversedZ => "depth <= 0.0",
    };
    let sample_empty_cond = match depth_mode {
        crate::camera_precision::DepthMode::ForwardZ => "sample_depth >= 1.0",
        crate::camera_precision::DepthMode::ReversedZ => "sample_depth <= 0.0",
    };
    crate::deferred_wgsl!("ssgi.wgsl")
        .replace("${depth_texture}", depth_texture)
        .replace("${fullscreen}", FULLSCREEN)
        .replace("${empty_cond}", empty_cond)
        .replace("${sample_empty_cond}", sample_empty_cond)
}

/// Packs the 160-byte `Ssgi` uniform buffer.
pub(crate) fn uniform(projection: &Matrix, size: (u32, u32)) -> [f32; 40] {
    let mut data = [0.0f32; 40];
    data[..16].copy_from_slice(projection);
    data[16..32].copy_from_slice(&invert(projection));
    data[32..36].copy_from_slice(&[SSGI_RADIUS, SSGI_INTENSITY, SSGI_THICKNESS, SSGI_MAX_PIXELS]);
    #[allow(clippy::cast_precision_loss, reason = "screen size in pixels")]
    let (w, h) = (size.0.max(1) as f32, size.1.max(1) as f32);
    data[36..40].copy_from_slice(&[w, h, 1.0 / w, 1.0 / h]);
    data
}
