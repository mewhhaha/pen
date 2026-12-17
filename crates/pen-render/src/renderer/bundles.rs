//! Replay stable depth-only mesh draws. Buffers still receive the current
//! transforms, morphs and joint palettes before the pass executes. Instanced
//! batches, solids and the camera's meshlet draws stay on the live path.
use super::{Drawing, GpuAsset, ReadyEntry, Shape, shadows::draw_casters};
use wgpu::{BindGroup, Buffer, Device, RenderBundle, RenderPass, RenderPipeline};

// Small passes rarely repay recording and tracking a separate bundle.
const MIN_DRAWS: usize = 16;

// Mesh slots own immutable geometry until State::retire drops the cache.
// Check the actual pipeline and bindings as well as dynamic offsets and LOD.
#[derive(Clone, PartialEq)]
struct Draw {
    mesh: usize,
    lod: u8,
    pipeline: RenderPipeline,
    group: BindGroup,
    offset: u32,
    skin: Option<u32>,
    morph: Option<(u64, u64)>,
}

#[derive(Default)]
struct View {
    draws: Vec<Draw>,
    groups: Option<(BindGroup, BindGroup)>,
    bundle: Option<RenderBundle>,
}

#[derive(PartialEq)]
struct Streams {
    skin: Option<BindGroup>,
    morph: Option<Buffer>,
    tangents: Buffer,
    extra: Buffer,
}

#[derive(Default)]
struct Slot {
    streams: Option<Streams>,
    views: Vec<View>,
}

#[derive(Default)]
pub(super) struct Cache {
    // Match the two palette slots used to preserve last frame's velocity.
    slots: [Slot; 2],
    slot: usize,
    // Each mesh has the same command in every map. Build its key once.
    keys: Vec<Draw>,
    visible: Vec<usize>,
    pub reused: u32,
    pub recorded: u32,
}

impl Cache {
    pub fn begin(
        &mut self,
        drawing: &Drawing<'_>,
        palette: usize,
        views: usize,
        casters: &[usize],
        ready: &[ReadyEntry],
    ) {
        let meshes = casters.partition_point(|&i| matches!(drawing.items[ready[i].item].shape, Shape::Mesh(_)));
        if meshes < MIN_DRAWS {
            *self = Self::default();
            return;
        }
        self.keys.clear();
        for &index in &casters[..meshes] {
            let e = &ready[index];
            let mesh = e.mesh.expect("a ready mesh has a slot");
            // Streaming meshes can have a slot before their geometry arrives.
            // Live drawing skips those entries until the upload completes.
            if !matches!(drawing.assets.current(mesh), Some(GpuAsset::Mesh(_))) {
                *self = Self::default();
                return;
            }
            let stage = e.stage(drawing.items) as usize;
            self.keys.push(Draw {
                mesh,
                lod: drawing.items[e.item].lod,
                pipeline: drawing.shader(e).shadow[stage].as_ref().unwrap().clone(),
                group: e.group.clone(),
                offset: e.offset,
                skin: e.skin,
                morph: e.morph,
            });
        }
        self.reused = 0;
        self.recorded = 0;
        self.slot = if drawing.skin.is_some() {
            palette
        } else {
            self.slots[1] = Slot::default();
            0
        };
        let slot = &mut self.slots[self.slot];
        let streams = Streams {
            skin: drawing.skin.cloned(),
            morph: drawing.morphed.cloned(),
            tangents: drawing.zero_tangents.clone(),
            extra: drawing.default_extra_attrs.clone(),
        };
        if slot.streams.as_ref() != Some(&streams) {
            slot.views.clear();
            slot.streams = Some(streams);
        }
        slot.views.resize_with(views, View::default);
    }

    #[allow(clippy::too_many_arguments, reason = "the view, its bindings and visible geometry")]
    pub fn cast(
        &mut self,
        device: &Device,
        pass: &mut RenderPass<'_>,
        drawing: &Drawing<'_>,
        casters: &[usize],
        ready: &[ReadyEntry],
        view: usize,
        scene: &BindGroup,
        lights: &BindGroup,
    ) {
        let mut live = casters;
        if !self.keys.is_empty() {
            let cached = &mut self.slots[self.slot].views[view];
            self.visible.clear();
            self.visible.extend(
                (0..self.keys.len()).filter(|&i| drawing.items[ready[casters[i]].item].views & (1 << view) != 0),
            );
            let groups = (scene.clone(), lights.clone());
            let draws = self.visible.iter().map(|&i| &self.keys[i]);
            if self.visible.len() < MIN_DRAWS {
                *cached = View::default();
            } else if cached.groups.as_ref() != Some(&groups) || !cached.draws.iter().eq(draws.clone()) {
                // A changing list draws directly. Record it only once it repeats.
                cached.groups = Some(groups);
                cached.draws.clear();
                cached.draws.extend(draws.cloned());
                cached.bundle = None;
            } else {
                let count = u32::try_from(self.visible.len()).expect("bounded shadow draw count");
                if cached.bundle.is_some() {
                    self.reused += count;
                } else {
                    self.recorded += count;
                    let entries = self.visible.iter().map(|&i| &ready[casters[i]]);
                    cached.bundle = Some(cached.record(device, drawing, entries));
                }
                pass.execute_bundles(cached.bundle.iter());
                live = &casters[self.keys.len()..];
            }
        }
        // Executing bundles clears all pass state, including groups 0 and 2.
        if !live.is_empty() {
            pass.set_bind_group(0, scene, &[]);
            pass.set_bind_group(2, lights, &[]);
            draw_casters(pass, drawing, live, ready, view);
        }
    }
}

impl View {
    fn record<'a>(
        &self,
        device: &Device,
        drawing: &Drawing<'_>,
        entries: impl Iterator<Item = &'a ReadyEntry>,
    ) -> RenderBundle {
        let (scene, lights) = self.groups.as_ref().unwrap();
        let mut out = device.create_render_bundle_encoder(&wgpu::RenderBundleEncoderDescriptor {
            label: Some("shadow meshes"),
            color_formats: &[],
            depth_stencil: Some(wgpu::RenderBundleDepthStencil {
                format: wgpu::TextureFormat::Depth32Float,
                depth_read_only: false,
                stencil_read_only: true,
            }),
            sample_count: 1,
            multiview: None,
        });
        out.set_bind_group(0, scene, &[]);
        out.set_bind_group(2, lights, &[]);
        let mut current = None;
        for (key, entry) in self.draws.iter().zip(entries) {
            if current != Some(&key.pipeline) {
                out.set_pipeline(&key.pipeline);
                current = Some(&key.pipeline);
            }
            out.set_bind_group(1, &key.group, &[key.offset]);
            let Some(GpuAsset::Mesh(mesh)) = drawing.assets.current(key.mesh) else {
                unreachable!("a ready mesh is loaded")
            };
            let (lod, count, joints) = drawing.mesh_streams(entry, mesh, |slot, b| out.set_vertex_buffer(slot, b));
            if let Some((group, at)) = joints {
                out.set_bind_group(3, group, &[at]);
            }
            out.set_index_buffer(mesh.indices.slice(..), wgpu::IndexFormat::Uint32);
            out.draw_indexed(lod.first..lod.first + lod.count, 0, 0..count);
        }
        out.finish(&Default::default())
    }
}
