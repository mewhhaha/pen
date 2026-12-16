//! Schedule individual lattice cells in storage order, preserving their
//! history across scrolls. A fixed ray budget avoids GPU readback and
//! makes the same sequence of edits produce the same refresh order.
use super::{DdgiFrameParams, DdgiGridConfig, DdgiVolume, RtLocalLight, Work};
use crate::culling::{Frustum, Sphere};

type Bounds = ([f32; 3], [f32; 3]);

pub(crate) struct Refresh<'a> {
    pub view: Frustum,
    pub geometry: &'a [Bounds],
    pub params: &'a DdgiFrameParams,
    pub lights: &'a [RtLocalLight],
}

#[derive(Default, Clone, Copy)]
struct Cell {
    visible: bool,
    age: u8,
    settling: u8,
}

#[derive(Default)]
pub(super) struct Schedule {
    cells: Vec<Cell>,
    sky: Option<[[f32; 3]; 4]>,
    lights: Vec<RtLocalLight>,
}

fn light_bounds(light: &RtLocalLight) -> Bounds {
    let [x, y, z, r] = light.position_range;
    ([x - r, y - r, z - r], [x + r, y + r, z + r])
}

impl Schedule {
    fn plan(
        &mut self,
        grid: &DdgiGridConfig,
        frame: u32,
        scroll: [i32; 3],
        delta: [i32; 3],
        input: &Refresh<'_>,
    ) -> (Work, u32) {
        let [nx, ny, nz] = grid.dims;
        let n = (nx * ny * nz) as usize;
        // The wired layouts are at most 8x4x8. The standalone API supports
        // larger grids and always dispatches the full rectangular lattice.
        assert!(n <= 256);
        self.cells.resize(n, Cell::default());
        let params = input.params;
        let sky = [params.sun_color, params.sun_direction, params.sky_zenith, params.sky_horizon];
        let global = self.sky.replace(sky);
        let reset = frame < 12 || params.reset_history || global.is_none();
        let mut dirty = [false; 256];
        // Expand each edited box by one cell to include the neighbours
        // interpolated at its boundary. Mark both sides of moves and removals.
        let mut mark = |(min, max): Bounds| {
            let axis = |k: usize| {
                let v = |p: f32| (p - grid.origin[k]) / grid.spacing[k];
                (v(min[k]).floor() as u32)..((v(max[k]).ceil() as u32).saturating_add(1).min(grid.dims[k]))
            };
            for y in axis(1) {
                for z in axis(2) {
                    for x in axis(0) {
                        dirty[((y * nz + z) * nx + x) as usize] = true;
                    }
                }
            }
        };
        if !reset {
            for &bounds in input.geometry {
                mark(bounds);
            }
            for i in 0..self.lights.len().max(input.lights.len()) {
                let old = self.lights.get(i);
                let current = input.lights.get(i);
                if old.map(bytemuck::bytes_of) != current.map(bytemuck::bytes_of) {
                    if let Some(light) = old {
                        mark(light_bounds(light));
                    }
                    if let Some(light) = current {
                        mark(light_bounds(light));
                    }
                }
            }
        }
        self.lights.clear();
        self.lights.extend_from_slice(input.lights);
        if global != Some(sky) {
            dirty.fill(true);
        }

        let radius = grid.spacing.iter().map(|s| s * s).sum::<f32>().sqrt();
        let mut ranked = [(0u16, 0u8, 0u8); 256];
        let mut hot = 0;
        let mut entered = 0;
        let mut required = 0;
        let wrap =
            |k: usize, v: u32| v.cast_signed().wrapping_add(scroll[k]).rem_euclid(grid.dims[k].cast_signed()) as u32;
        for (i, key) in ranked[..n].iter_mut().enumerate() {
            let id = i as u32;
            let [x, y, z] = [id % nx, id / (nx * nz), (id / nx) % nz];
            let slot = ((wrap(1, y) * nz + wrap(2, z)) * nx + wrap(0, x)) as usize;
            let cell = &mut self.cells[slot];
            let fresh = [x, y, z]
                .iter()
                .enumerate()
                .any(|(k, &v)| !(0..grid.dims[k].cast_signed()).contains(&v.cast_signed().saturating_add(delta[k])));
            let center = [0, 1, 2].map(|k| grid.origin[k] + [x, y, z][k] as f32 * grid.spacing[k]);
            let visible = input.view.sees(&Sphere { center, radius });
            if fresh {
                entered += 1;
            }
            if reset || fresh {
                *cell = Cell::default();
            }
            // Hysteresis needs multiple observations after a change. This
            // estimates convergence without mapping GPU textures on the CPU.
            if !reset && (dirty[i] || fresh || (visible && !cell.visible)) {
                cell.settling = 6;
            }
            cell.visible = visible;
            cell.age = cell.age.saturating_add(1);
            let unstable = cell.settling > 0;
            hot += usize::from(unstable);
            // Never reuse history for a wrapped cell. Bound staleness even
            // behind the camera so distant bounces continue to propagate.
            let mandatory = fresh || cell.age >= 8;
            required += usize::from(mandatory);
            let rate = 1 + u16::from(visible) + 2 * u16::from(unstable);
            let score = if mandatory { 255 } else { rate * u16::from(cell.age) };
            // Permute ties so a partial refresh covers the whole volume.
            *key = (score, id as u8, slot as u8);
        }
        let count = if reset { n } else { (n.div_ceil(4) + hot.div_ceil(4)).max(required).min(n) };
        let mut work = Work::default();
        if count < n {
            work.len = count as u32;
            ranked[..n]
                .select_nth_unstable_by_key(count, |&(score, id, _)| std::cmp::Reverse((score, id.wrapping_mul(157))));
        }
        for (i, &(_, id, slot)) in ranked[..count].iter().enumerate() {
            let cell = &mut self.cells[slot as usize];
            cell.age = 0;
            cell.settling = cell.settling.saturating_sub(1);
            if count < n {
                work.ids[i / 16][(i / 4) % 4] |= u32::from(id) << (8 * (i % 4));
            }
        }
        (work, entered)
    }
}

impl DdgiVolume {
    /// Explicit grids must keep their authored origin. Scroll only for
    /// integer-cell translations of the same layout.
    pub(crate) fn follow(&mut self, desired: &DdgiGridConfig) -> bool {
        let c = self.config;
        if c.dims != desired.dims || c.spacing != desired.spacing || c.rays_per_probe != desired.rays_per_probe {
            return false;
        }
        let steps = [0, 1, 2].map(|k| (desired.origin[k] - c.origin[k]) / c.spacing[k]);
        if steps.iter().any(|s| !s.is_finite() || (s - s.round()).abs() > 0.0001) {
            return false;
        }
        self.scroll_to_center([0, 1, 2].map(|k| desired.origin[k] + 0.5 * (c.dims[k] - 1) as f32 * c.spacing[k]));
        self.config.origin = desired.origin;
        true
    }

    pub(crate) fn refresh(
        &mut self,
        device: &wgpu::Device,
        encoder: &mut wgpu::CommandEncoder,
        scene: &super::TlasSceneGpu,
        input: &Refresh<'_>,
        stats: &mut crate::RenderStats,
    ) {
        let (work, entered) =
            self.schedule.plan(&self.config, self.frame_index, self.scroll_offset, self.pending_scroll_delta, input);
        let total = self.config.dims.iter().product::<u32>();
        let active = if work.len == 0 { total } else { work.len };
        stats.probes += active;
        stats.rays += active * self.config.rays_per_probe;
        stats.scroll_in += entered;
        self.dispatch(device, encoder, scene, input.params, input.lights, work);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn selected(work: &Work, count: usize) -> Vec<usize> {
        if work.len == 0 {
            return (0..count).collect();
        }
        (0..work.len as usize).map(|i| ((work.ids[i / 16][(i / 4) % 4] >> (8 * (i % 4))) & 255) as usize).collect()
    }

    #[test]
    fn refresh_covers_every_cell_and_prioritizes_both_sides_of_scrolls() {
        let grid = DdgiGridConfig { dims: [8, 4, 8], origin: [0.0; 3], spacing: [1.0; 3], ..Default::default() };
        let mut schedule = Schedule::default();
        let params = DdgiFrameParams::default();
        let mut input =
            Refresh { view: Frustum::new(&crate::matrix::IDENTITY), geometry: &[], params: &params, lights: &[] };
        let mut last = [0; 256];
        for frame in 0..64 {
            let (work, entered) = schedule.plan(&grid, frame, [0; 3], [0; 3], &input);
            assert_eq!(entered, 0);
            let mut ids = selected(&work, 256);
            ids.sort_unstable();
            ids.dedup();
            assert_eq!(ids.len(), if frame < 12 { 256 } else { 64 });
            for i in ids {
                last[i] = frame;
            }
            assert!(last.iter().all(|&ts| frame - ts < 8));
        }
        let delta = [-1, 0, 2];
        let (work, entered) = schedule.plan(&grid, 64, delta, delta, &input);
        let ids = selected(&work, 256);
        assert_eq!(entered, 256 - 7 * 4 * 6);
        for id in 0..256 {
            if id % 8 == 0 || (id / 8) % 8 >= 6 {
                assert!(ids.contains(&id));
            }
        }
        let (all, entered) = schedule.plan(&grid, 65, [7, 0, 2], [8, 0, 0], &input);
        assert_eq!(entered, 256);
        assert_eq!(selected(&all, 256).len(), 256);
        let cut_params = DdgiFrameParams { reset_history: true, ..params };
        input.params = &cut_params;
        let (cut, _) = schedule.plan(&grid, 66, [7, 0, 2], [0; 3], &input);
        assert_eq!(selected(&cut, 256).len(), 256);
    }
}
