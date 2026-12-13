// Material shaders (WGSL assets) and the pipelines they draw with, which the
// loader's threads compile in the background: the variants a shader's loaded
// materials draw with, for the sample counts frames draw at.
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU8, Ordering};
use std::task::{Context, Poll, Waker};

use anyhow::{Result, bail};

use crate::asset_store::{MESH_TANGENT_FLOATS, MESH_VERTEX_FLOATS};
use crate::camera_precision::DepthMode;
use crate::pipeline_cache::PipelineCache;
use crate::post::SCENE_FORMAT;

/// What compiling a shader's pipelines needs; cheap to clone, shareable
/// between threads.
#[derive(Clone)]
pub(crate) struct PipelineContext {
    pub device: wgpu::Device,
    /// The scene uniform's group, then the draw's.
    pub layout: wgpu::PipelineLayout,
    /// The same with a skinned draw's joint matrices after them.
    pub skinned_layout: wgpu::PipelineLayout,
    /// The layout every sprite pipeline shares.
    pub sprite_layout: wgpu::PipelineLayout,
    /// The groups of those layouts.
    pub scene_group: wgpu::BindGroupLayout,
    pub draw_group: wgpu::BindGroupLayout,
    pub skin_group: wgpu::BindGroupLayout,
    /// The frame's clustered lights (lights.rs), group 2 of every mesh
    /// pipeline.
    pub lights_group: wgpu::BindGroupLayout,
    pub sprite_group: wgpu::BindGroupLayout,
    /// The format frames draw in and sprites blend over: the swapchain's, or
    /// for HDR a floating-point picture's.
    pub format: wgpu::TextureFormat,
    /// How the surface shows colours, which the present pass tones for.
    pub display: crate::Display,
    /// Where compiled pipelines are kept between runs, if anywhere.
    pub cache: PipelineCache,
    /// Active scene depth mode (`0` = `ForwardZ`, `1` = `ReversedZ`), shared with loader threads.
    pub depth_mode: Arc<AtomicU8>,
}

impl PipelineContext {
    pub fn depth_mode(&self) -> DepthMode {
        if self.depth_mode.load(Ordering::Acquire) == 1 { DepthMode::ReversedZ } else { DepthMode::ForwardZ }
    }

    pub fn with_depth_mode(&self, mode: DepthMode) -> Self {
        Self { depth_mode: Arc::new(AtomicU8::new(u8::from(mode == DepthMode::ReversedZ))), ..self.clone() }
    }

    pub fn set_depth_mode(&self, mode: DepthMode) {
        self.depth_mode.store(u8::from(mode == DepthMode::ReversedZ), Ordering::Release);
    }
}

/// What error scopes caught: Ok once they come back empty, else the
/// message. Natively it is ready at once; in the browser it settles later.
#[cfg(not(target_arch = "wasm32"))]
pub(crate) type Check = Pin<Box<dyn Future<Output = Result<(), String>> + Send>>;
#[cfg(target_arch = "wasm32")]
pub(crate) type Check = Pin<Box<dyn Future<Output = Result<(), String>>>>;

/// Runs `work` inside error scopes, popped before returning so that other
/// work cannot land in them, and returns what it made with the check of
/// what they caught: the allocation failure over follow-on "invalid
/// resource" errors.
pub(crate) fn scoped<T>(device: &wgpu::Device, work: impl FnOnce() -> T) -> (T, Check) {
    let internal = device.push_error_scope(wgpu::ErrorFilter::Internal);
    let memory = device.push_error_scope(wgpu::ErrorFilter::OutOfMemory);
    let validation = device.push_error_scope(wgpu::ErrorFilter::Validation);
    let value = work();
    // Popped in reverse.
    let validation = validation.pop();
    let memory = memory.pop();
    let internal = internal.pop();
    let check = async move {
        let (validation, memory, internal) = (validation.await, memory.await, internal.await);
        match memory.or(validation).or(internal) {
            Some(error) => Err(error.to_string()),
            None => Ok(()),
        }
    };
    (value, Box::pin(check))
}

/// `work`'s result once its error scopes come back empty.
pub(crate) async fn checked<T>(device: &wgpu::Device, work: impl FnOnce() -> T) -> Result<T, String> {
    let (value, check) = scoped(device, work);
    check.await.map(|()| value)
}

#[cfg(target_arch = "wasm32")]
mod browser;
#[cfg(target_arch = "wasm32")]
pub(crate) use browser::pipeline as checked_pipeline;
#[cfg(not(target_arch = "wasm32"))]
pub(crate) use checked as checked_pipeline;

/// The check's outcome if it has settled, without waiting for it.
pub(crate) fn settled(check: &mut Check) -> Option<Result<(), String>> {
    match check.as_mut().poll(&mut Context::from_waker(Waker::noop())) {
        Poll::Ready(result) => Some(result),
        Poll::Pending => None,
    }
}

/// A WGSL module, or the compiler's errors.
pub(crate) async fn compile_shader(device: &wgpu::Device, bytes: &[u8]) -> Result<(wgpu::ShaderModule, String)> {
    let code = crate::lights::shader_for_device(device, std::str::from_utf8(bytes)?.to_owned());
    // WebGPU validates new modules in the same queue that presents frames.
    // Wait for each validation before submitting another burst of WGSL.
    // Pipeline compilation and asset fetches can still run concurrently.
    #[cfg(target_arch = "wasm32")]
    static VALIDATION: futures_util::lock::Mutex<()> = futures_util::lock::Mutex::new(());
    #[cfg(target_arch = "wasm32")]
    let _validation = VALIDATION.lock().await;
    let module = checked(device, || {
        device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: None,
            source: wgpu::ShaderSource::Wgsl(code.as_str().into()),
        })
    })
    .await;
    match module {
        Ok(module) => Ok((module, code)),
        Err(message) => bail!(message),
    }
}

/// Each `@vertex fn NAME` in the code (`/@vertex\s+fn\s+NAME\b/`): its
/// name and the code after it.
fn vertex_entry_points(code: &str) -> impl Iterator<Item = (&str, &str)> {
    code.match_indices("@vertex").filter_map(|(at, marker)| {
        let after = &code[at + marker.len()..];
        let after_fn = after.trim_start();
        let named = after_fn.strip_prefix("fn").filter(|_| after_fn.len() < after.len())?;
        let name = named.trim_start();
        if name.len() == named.len() {
            return None;
        }
        let end = name.find(|c: char| !(c.is_alphanumeric() || c == '_')).unwrap_or(name.len());
        Some((&name[..end], &name[end..]))
    })
}

/// Whether a shader draws sprites (its `vertex` entry point takes only
/// builtins), or None if it has no `vertex` entry point.
pub(crate) fn draws_sprites(code: &str) -> Option<bool> {
    let (_, rest) = vertex_entry_points(code).find(|&(name, _)| name == "vertex")?;
    let inputs = rest.trim_start().strip_prefix('(')?;
    let inputs = &inputs[..inputs.find(')')?];
    Some(inputs.split(',').all(|input| input.trim().is_empty() || input.trim().starts_with("@builtin")))
}

/// Whether it has a `vertex_instanced` entry point.
pub(crate) fn has_instancing(code: &str) -> bool {
    vertex_entry_points(code).any(|(name, _)| name == "vertex_instanced")
}

/// Whether it consumes mesh-owned persistent instance records.
pub(crate) fn has_persistent(code: &str) -> bool {
    vertex_entry_points(code).any(|(name, _)| name == "vertex_persistent")
}

/// Whether it has a `vertex_skinned` entry point, which takes a skinned
/// mesh's joints and weights (locations 9 and 10) and its joint matrices
/// (group 2).
pub(crate) fn has_skinning(code: &str) -> bool {
    vertex_entry_points(code).any(|(name, _)| name == "vertex_skinned")
}

/// How a pipeline's vertices come: a mesh's alone, with each instance's
/// transform and parameters, or with a skinned mesh's joints and weights.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Stage {
    Plain,
    Instanced,
    Skinned,
    Persistent,
}

impl Stage {
    pub const ALL: [Stage; 4] = [Stage::Plain, Stage::Instanced, Stage::Skinned, Stage::Persistent];

    fn entry_point(self) -> &'static str {
        match self {
            Stage::Plain => "vertex",
            Stage::Instanced => "vertex_instanced",
            Stage::Skinned => "vertex_skinned",
            Stage::Persistent => "vertex_persistent",
        }
    }

    fn layout(self, context: &PipelineContext) -> &wgpu::PipelineLayout {
        if self == Stage::Skinned { &context.skinned_layout } else { &context.layout }
    }
}

/// How far its vertex stage may move a vertex from where its mesh puts it,
/// in the mesh's units, as the shader declares it (`const bounds_margin =
/// 0.25;`): frames cull its draws by their mesh's bounds grown by as much.
/// None if it does not say, or says something other than a finite number
/// of at least zero, which is never culled.
pub(crate) fn bounds_margin(code: &str) -> Option<f32> {
    const NAME: &str = "const bounds_margin";
    code.match_indices(NAME).find_map(|(at, _)| {
        // Not in a comment, and the whole name.
        let line = &code[code[..at].rfind('\n').map_or(0, |start| start + 1)..at];
        let rest = &code[at + NAME.len()..];
        if !line.trim().is_empty() || rest.starts_with(|c: char| c.is_alphanumeric() || c == '_') {
            return None;
        }
        let rest = rest.trim_start();
        let rest = match rest.strip_prefix(':') {
            Some(typed) => typed.trim_start().strip_prefix("f32")?,
            None => rest,
        };
        let value = rest.trim_start().strip_prefix('=')?;
        let value = value[..value.find(';')?].trim();
        let value: f32 = value.strip_suffix('f').unwrap_or(value).parse().ok()?;
        (value.is_finite() && value >= 0.0).then_some(value)
    })
}

/// Which of a shader's pipelines: opaque surfaces (alone, instanced, or
/// skinned and posed), translucent ones blended over them, and overlays
/// drawn once dimmed where the scene hides them and once at full strength
/// where it does not.
#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub(crate) struct Variants(u16);

const VARIANT_NAMES: [(Variants, &str); 13] = [
    (Variants::PERSISTENT, "persistent"),
    (Variants::INSET_PERSISTENT, "inset_persistent"),
    (Variants::OPAQUE, "opaque"),
    (Variants::TRANSLUCENT, "translucent"),
    (Variants::OCCLUDED, "occluded"),
    (Variants::VISIBLE, "visible"),
    (Variants::INSTANCED, "instanced"),
    (Variants::SKINNED, "skinned"),
    (Variants::SKINNED_TRANSLUCENT, "skinned_translucent"),
    (Variants::INSET, "inset"),
    (Variants::INSET_BLENDED, "inset_blended"),
    (Variants::INSET_SKINNED, "inset_skinned"),
    (Variants::INSET_SKINNED_BLENDED, "inset_skinned_blended"),
];

impl std::fmt::Debug for Variants {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let names: Vec<&str> =
            VARIANT_NAMES.iter().filter(|(variant, _)| self.contains(*variant)).map(|(_, name)| *name).collect();
        write!(formatter, "{}", if names.is_empty() { "none".to_owned() } else { names.join("+") })
    }
}

impl Variants {
    pub const PERSISTENT: Variants = Variants(256);
    pub const INSET_PERSISTENT: Variants = Variants(512);
    pub const NONE: Variants = Variants(0);
    pub const OPAQUE: Variants = Variants(1);
    pub const TRANSLUCENT: Variants = Variants(2);
    pub const OCCLUDED: Variants = Variants(4);
    pub const VISIBLE: Variants = Variants(8);
    pub const INSTANCED: Variants = Variants(16);
    pub const SKINNED: Variants = Variants(32);
    pub const INSET: Variants = Variants(64);
    pub const INSET_BLENDED: Variants = Variants(128);
    pub const SKINNED_TRANSLUCENT: Variants = Variants(1024);
    pub const INSET_SKINNED: Variants = Variants(2048);
    pub const INSET_SKINNED_BLENDED: Variants = Variants(4096);

    pub fn is_empty(self) -> bool {
        self.0 == 0
    }
    pub fn contains(self, other: Variants) -> bool {
        self.0 & other.0 == other.0
    }
    pub fn without(self, other: Variants) -> Variants {
        Variants(self.0 & !other.0)
    }
    /// Each variant it has, alone.
    pub fn each(self) -> impl Iterator<Item = Variants> {
        VARIANT_NAMES.into_iter().map(|(variant, _)| variant).filter(move |&variant| self.contains(variant))
    }
}

impl std::ops::BitOr for Variants {
    type Output = Variants;
    fn bitor(self, other: Variants) -> Variants {
        Variants(self.0 | other.0)
    }
}

impl std::ops::BitOrAssign for Variants {
    fn bitor_assign(&mut self, other: Variants) {
        self.0 |= other.0;
    }
}

/// Some of a shader's pipelines for one sample count.
#[derive(Clone, Default)]
pub(crate) struct Pipelines {
    pub opaque: Option<wgpu::RenderPipeline>,
    pub translucent: Option<wgpu::RenderPipeline>,
    pub occluded: Option<wgpu::RenderPipeline>,
    pub visible: Option<wgpu::RenderPipeline>,
    pub instanced: Option<wgpu::RenderPipeline>,
    pub persistent: Option<wgpu::RenderPipeline>,
    pub inset_persistent: Option<wgpu::RenderPipeline>,
    pub skinned: Option<wgpu::RenderPipeline>,
    pub skinned_translucent: Option<wgpu::RenderPipeline>,
    pub inset: Option<wgpu::RenderPipeline>,
    pub inset_blended: Option<wgpu::RenderPipeline>,
    pub inset_skinned: Option<wgpu::RenderPipeline>,
    pub inset_skinned_blended: Option<wgpu::RenderPipeline>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Layer {
    Opaque,
    Translucent,
    Occluded,
    Visible,
}

impl Pipelines {
    /// The variants it has.
    pub fn variants(&self) -> Variants {
        [
            (&self.opaque, Variants::OPAQUE),
            (&self.translucent, Variants::TRANSLUCENT),
            (&self.occluded, Variants::OCCLUDED),
            (&self.visible, Variants::VISIBLE),
            (&self.instanced, Variants::INSTANCED),
            (&self.persistent, Variants::PERSISTENT),
            (&self.inset_persistent, Variants::INSET_PERSISTENT),
            (&self.skinned, Variants::SKINNED),
            (&self.skinned_translucent, Variants::SKINNED_TRANSLUCENT),
            (&self.inset, Variants::INSET),
            (&self.inset_blended, Variants::INSET_BLENDED),
            (&self.inset_skinned, Variants::INSET_SKINNED),
            (&self.inset_skinned_blended, Variants::INSET_SKINNED_BLENDED),
        ]
        .into_iter()
        .filter(|(pipeline, _)| pipeline.is_some())
        .fold(Variants::NONE, |variants, (_, variant)| variants | variant)
    }

    /// Takes `other`'s pipelines in where it has none.
    pub fn merge(&mut self, other: Pipelines) {
        for (mine, theirs) in [
            (&mut self.opaque, other.opaque),
            (&mut self.translucent, other.translucent),
            (&mut self.occluded, other.occluded),
            (&mut self.visible, other.visible),
            (&mut self.instanced, other.instanced),
            (&mut self.persistent, other.persistent),
            (&mut self.inset_persistent, other.inset_persistent),
            (&mut self.skinned, other.skinned),
            (&mut self.skinned_translucent, other.skinned_translucent),
            (&mut self.inset, other.inset),
            (&mut self.inset_blended, other.inset_blended),
            (&mut self.inset_skinned, other.inset_skinned),
            (&mut self.inset_skinned_blended, other.inset_skinned_blended),
        ] {
            if mine.is_none() {
                *mine = theirs;
            }
        }
    }
}

const MESH_ATTRIBUTES: [wgpu::VertexAttribute; 4] = [
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x3, offset: 0, shader_location: 0 },
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x3, offset: 12, shader_location: 1 },
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x2, offset: 24, shader_location: 2 },
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x2, offset: 32, shader_location: 8 },
];
// Each vertex's tangent (xyz and the handedness w), the second buffer of every
// mesh pipeline: the mesh's own, or a shared stream of zeros. Location 11, as 3
// to 7 are an instance's and 8 to 10 the mesh's shader attributes and skin.
const TANGENT_ATTRIBUTES: [wgpu::VertexAttribute; 1] =
    [wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 0, shader_location: 11 }];
/// Bytes of a tangent.
pub(crate) const TANGENT_BYTES: u64 = (MESH_TANGENT_FLOATS * 4) as u64;
// Optional secondary UV (`TEXCOORD_1`, location 12) and linear RGBA vertex color
// (`COLOR_0`, location 13): always bound (mesh's own or shared default white).
const EXTRA_VERTEX_ATTRIBUTES: [wgpu::VertexAttribute; 2] = [
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x2, offset: 0, shader_location: 12 },
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 8, shader_location: 13 },
];
/// Bytes per vertex of `[uv1.x, uv1.y, r, g, b, a]`.
pub(crate) const EXTRA_VERTEX_BYTES: u64 = 24;
// A skinned mesh's third buffer: each vertex's four joints and weights.
const SKIN_ATTRIBUTES: [wgpu::VertexAttribute; 2] = [
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Uint16x4, offset: 0, shader_location: 9 },
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 8, shader_location: 10 },
];
/// Bytes of a skinned mesh's joints and weights a vertex.
pub(crate) const SKIN_VERTEX_BYTES: u64 = 24;
const INSTANCE_ATTRIBUTES: [wgpu::VertexAttribute; 5] = [
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 0, shader_location: 3 },
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 16, shader_location: 4 },
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 32, shader_location: 5 },
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 48, shader_location: 6 },
    wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 64, shader_location: 7 },
];

/// The buffers a mesh pipeline reads: the mesh's vertices, its tangents,
/// optional instancing/skinning at slot 2, and extra attributes (`uv1`, `color`)
/// at the trailing slot (slot 2 for `Plain`, slot 3 for `Instanced`/`Persistent`/`Skinned`).
fn vertex_buffers(stage: Stage) -> Vec<Option<wgpu::VertexBufferLayout<'static>>> {
    let mut buffers = vec![
        Some(wgpu::VertexBufferLayout {
            array_stride: (MESH_VERTEX_FLOATS * 4) as u64,
            step_mode: wgpu::VertexStepMode::Vertex,
            attributes: &MESH_ATTRIBUTES,
        }),
        Some(wgpu::VertexBufferLayout {
            array_stride: TANGENT_BYTES,
            step_mode: wgpu::VertexStepMode::Vertex,
            attributes: &TANGENT_ATTRIBUTES,
        }),
    ];
    match stage {
        Stage::Plain => {}
        Stage::Instanced | Stage::Persistent => buffers.push(Some(wgpu::VertexBufferLayout {
            array_stride: 80,
            step_mode: wgpu::VertexStepMode::Instance,
            attributes: &INSTANCE_ATTRIBUTES,
        })),
        Stage::Skinned => buffers.push(Some(wgpu::VertexBufferLayout {
            array_stride: SKIN_VERTEX_BYTES,
            step_mode: wgpu::VertexStepMode::Vertex,
            attributes: &SKIN_ATTRIBUTES,
        })),
    }
    buffers.push(Some(wgpu::VertexBufferLayout {
        array_stride: EXTRA_VERTEX_BYTES,
        step_mode: wgpu::VertexStepMode::Vertex,
        attributes: &EXTRA_VERTEX_ATTRIBUTES,
    }));
    buffers
}

// Surfaces that write depth stamp their material's aberration mark into the
// stencil, which the last pass reads.
fn stamping(depth_write: bool) -> wgpu::StencilFaceState {
    wgpu::StencilFaceState {
        compare: wgpu::CompareFunction::Always,
        pass_op: if depth_write { wgpu::StencilOperation::Replace } else { wgpu::StencilOperation::Keep },
        ..Default::default()
    }
}

/// One of a shader's scene pipelines.
fn variant_of(
    context: &PipelineContext,
    module: &wgpu::ShaderModule,
    samples: u32,
    depth_write: bool,
    depth_compare: wgpu::CompareFunction,
    blend: Option<wgpu::BlendState>,
    stage: Stage,
) -> wgpu::RenderPipeline {
    let buffers = vertex_buffers(stage);
    context.device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: None,
        layout: Some(stage.layout(context)),
        vertex: wgpu::VertexState {
            module,
            entry_point: Some(stage.entry_point()),
            compilation_options: Default::default(),
            buffers: &buffers,
        },
        primitive: wgpu::PrimitiveState {
            topology: wgpu::PrimitiveTopology::TriangleList,
            cull_mode: Some(wgpu::Face::Back),
            front_face: wgpu::FrontFace::Ccw,
            ..Default::default()
        },
        depth_stencil: Some(wgpu::DepthStencilState {
            format: wgpu::TextureFormat::Depth24PlusStencil8,
            depth_write_enabled: Some(depth_write),
            depth_compare: Some(depth_compare),
            stencil: wgpu::StencilState {
                front: stamping(depth_write),
                back: stamping(depth_write),
                read_mask: !0,
                write_mask: !0,
            },
            bias: Default::default(),
        }),
        multisample: wgpu::MultisampleState { count: samples, ..Default::default() },
        fragment: Some(wgpu::FragmentState {
            module,
            entry_point: Some("fragment"),
            compilation_options: Default::default(),
            targets: &[Some(wgpu::ColorTargetState {
                format: SCENE_FORMAT,
                blend,
                write_mask: wgpu::ColorWrites::ALL,
            })],
        }),
        multiview_mask: None,
        cache: context.cache.get(),
    })
}

/// The `variants` of a shader's pipelines for `samples` per pixel (its
/// instanced one only if it has a `vertex_instanced` entry point, its
/// skinned one only with `vertex_skinned`).
pub(crate) fn pipelines(
    context: &PipelineContext,
    module: &wgpu::ShaderModule,
    instancing: bool,
    skinning: bool,
    persistent: bool,
    samples: u32,
    variants: Variants,
) -> Pipelines {
    use wgpu::{BlendFactor, BlendOperation, CompareFunction};
    let make =
        |variant: Variants, depth_write: bool, depth_compare, blend: Option<wgpu::BlendComponent>, stage: Stage| {
            if !variants.contains(variant) {
                return None;
            }
            // Opaque surfaces draw alpha 0 over the 1 the scene clears to, so that alpha
            // is the share of the sky: what a reflection probe's capture fills in
            // (probe_finalise.wgsl). Surfaces drawn over the picture (translucent
            // ones, overlays) leave the alpha it has. Insets retain their authored
            // alpha for coverage when composited over the finished frame.
            let blending = if variant == Variants::INSET
                || variant == Variants::INSET_PERSISTENT
                || variant == Variants::INSET_SKINNED
            {
                None
            } else if variant == Variants::INSET_BLENDED || variant == Variants::INSET_SKINNED_BLENDED {
                Some(wgpu::BlendState::ALPHA_BLENDING)
            } else {
                Some(wgpu::BlendState {
                    color: blend.unwrap_or(wgpu::BlendComponent::REPLACE),
                    alpha: wgpu::BlendComponent {
                        src_factor: BlendFactor::Zero,
                        dst_factor: if blend.is_some() { BlendFactor::One } else { BlendFactor::Zero },
                        operation: BlendOperation::Add,
                    },
                })
            };
            Some(variant_of(context, module, samples, depth_write, depth_compare, blending, stage))
        };
    let depth_mode = context.depth_mode();
    let near = depth_mode.compare_nearer();
    let near_eq = depth_mode.compare_nearer_or_equal();
    let far = depth_mode.compare_farther();
    Pipelines {
        persistent: if persistent { make(Variants::PERSISTENT, true, near, None, Stage::Persistent) } else { None },
        inset_persistent: if persistent {
            make(Variants::INSET_PERSISTENT, true, CompareFunction::Less, None, Stage::Persistent)
        } else {
            None
        },
        opaque: make(Variants::OPAQUE, true, near, None, Stage::Plain),
        inset: make(Variants::INSET, true, CompareFunction::Less, None, Stage::Plain),
        inset_blended: make(Variants::INSET_BLENDED, false, CompareFunction::Less, None, Stage::Plain),
        translucent: make(
            Variants::TRANSLUCENT,
            false,
            near,
            Some(wgpu::BlendComponent {
                src_factor: BlendFactor::SrcAlpha,
                dst_factor: BlendFactor::OneMinusSrcAlpha,
                operation: BlendOperation::Add,
            }),
            Stage::Plain,
        ),
        // The blend constant is OCCLUDED_STRENGTH.
        occluded: make(
            Variants::OCCLUDED,
            false,
            far,
            Some(wgpu::BlendComponent {
                src_factor: BlendFactor::Constant,
                dst_factor: BlendFactor::OneMinusConstant,
                operation: BlendOperation::Add,
            }),
            Stage::Plain,
        ),
        visible: make(Variants::VISIBLE, true, near_eq, None, Stage::Plain),
        instanced: if instancing { make(Variants::INSTANCED, true, near, None, Stage::Instanced) } else { None },
        skinned: if skinning { make(Variants::SKINNED, true, near, None, Stage::Skinned) } else { None },
        skinned_translucent: if skinning {
            make(
                Variants::SKINNED_TRANSLUCENT,
                false,
                near,
                Some(wgpu::BlendComponent {
                    src_factor: BlendFactor::SrcAlpha,
                    dst_factor: BlendFactor::OneMinusSrcAlpha,
                    operation: BlendOperation::Add,
                }),
                Stage::Skinned,
            )
        } else {
            None
        },
        inset_skinned: if skinning {
            make(Variants::INSET_SKINNED, true, CompareFunction::Less, None, Stage::Skinned)
        } else {
            None
        },
        inset_skinned_blended: if skinning {
            make(Variants::INSET_SKINNED_BLENDED, false, CompareFunction::Less, None, Stage::Skinned)
        } else {
            None
        },
    }
}

/// A shader's Weighted Blended OIT pipeline (dual `accum: Rgba16Float` + `reveal: R8Unorm` targets,
/// depth-tested without depth writes).
#[cfg_attr(not(feature = "render-oit"), allow(dead_code))]
pub(crate) fn oit_pipeline(
    context: &PipelineContext,
    module: &wgpu::ShaderModule,
    samples: u32,
    stage: Stage,
) -> wgpu::RenderPipeline {
    let buffers = vertex_buffers(stage);
    context.device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("oit_mesh"),
        layout: Some(stage.layout(context)),
        vertex: wgpu::VertexState {
            module,
            entry_point: Some(stage.entry_point()),
            compilation_options: Default::default(),
            buffers: &buffers,
        },
        primitive: wgpu::PrimitiveState {
            topology: wgpu::PrimitiveTopology::TriangleList,
            cull_mode: Some(wgpu::Face::Back),
            front_face: wgpu::FrontFace::Ccw,
            ..Default::default()
        },
        depth_stencil: Some(wgpu::DepthStencilState {
            format: wgpu::TextureFormat::Depth24PlusStencil8,
            depth_write_enabled: Some(false),
            depth_compare: Some(context.depth_mode().compare_nearer()),
            stencil: wgpu::StencilState {
                front: stamping(false),
                back: stamping(false),
                read_mask: !0,
                write_mask: !0,
            },
            bias: Default::default(),
        }),
        multisample: wgpu::MultisampleState { count: samples.max(1), ..Default::default() },
        fragment: Some(wgpu::FragmentState {
            module,
            entry_point: Some("fragment_oit"),
            compilation_options: Default::default(),
            targets: &crate::oit::oit_color_targets(),
        }),
        multiview_mask: None,
        cache: context.cache.get(),
    })
}

/// A shader's depth-only pipeline into the shadow map.
pub(crate) fn shadow_pipeline(
    context: &PipelineContext,
    module: &wgpu::ShaderModule,
    stage: Stage,
) -> wgpu::RenderPipeline {
    let buffers = vertex_buffers(stage);
    context.device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("shadow"),
        layout: Some(stage.layout(context)),
        vertex: wgpu::VertexState {
            module,
            entry_point: Some(stage.entry_point()),
            compilation_options: Default::default(),
            buffers: &buffers,
        },
        primitive: wgpu::PrimitiveState {
            topology: wgpu::PrimitiveTopology::TriangleList,
            cull_mode: Some(wgpu::Face::Back),
            front_face: wgpu::FrontFace::Ccw,
            ..Default::default()
        },
        depth_stencil: Some(wgpu::DepthStencilState {
            format: wgpu::TextureFormat::Depth32Float,
            depth_write_enabled: Some(true),
            depth_compare: Some(wgpu::CompareFunction::Less),
            stencil: Default::default(),
            bias: wgpu::DepthBiasState { constant: 2, slope_scale: 2.0, clamp: 0.0 },
        }),
        multisample: Default::default(),
        fragment: None,
        multiview_mask: None,
        cache: context.cache.get(),
    })
}

/// A sprite shader's pipeline, blending over the output format.
pub(crate) fn sprite_pipeline(context: &PipelineContext, module: &wgpu::ShaderModule) -> wgpu::RenderPipeline {
    use wgpu::{BlendComponent, BlendFactor, BlendOperation};
    context.device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("sprite"),
        layout: Some(&context.sprite_layout),
        vertex: wgpu::VertexState {
            module,
            entry_point: Some("vertex"),
            compilation_options: Default::default(),
            buffers: &[],
        },
        primitive: wgpu::PrimitiveState::default(),
        depth_stencil: None,
        multisample: Default::default(),
        fragment: Some(wgpu::FragmentState {
            module,
            entry_point: Some("fragment"),
            compilation_options: Default::default(),
            targets: &[Some(wgpu::ColorTargetState {
                format: context.format,
                blend: Some(wgpu::BlendState {
                    color: BlendComponent {
                        src_factor: BlendFactor::SrcAlpha,
                        dst_factor: BlendFactor::OneMinusSrcAlpha,
                        operation: BlendOperation::Add,
                    },
                    alpha: BlendComponent {
                        src_factor: BlendFactor::One,
                        dst_factor: BlendFactor::OneMinusSrcAlpha,
                        operation: BlendOperation::Add,
                    },
                }),
                write_mask: wgpu::ColorWrites::ALL,
            })],
        }),
        multiview_mask: None,
        cache: context.cache.get(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sorts_sprite_shaders_from_mesh_shaders() {
        let sprite =
            "@vertex fn vertex(@builtin(vertex_index) vertex: u32, @builtin(instance_index) index: u32) -> Corner {";
        let mesh = "@vertex fn vertex(input: VertexInput) -> VertexOutput {";
        assert_eq!(draws_sprites(sprite), Some(true));
        assert_eq!(draws_sprites(mesh), Some(false));
        assert_eq!(draws_sprites("@vertex fn vertex_instanced(input: I) {}"), None);
        assert!(has_instancing("@vertex\nfn vertex_instanced(input: I) {}"));
        assert!(!has_instancing("@vertex fn vertex_instancedx(input: I) {}"));
        assert!(!has_instancing("@vertexfn vertex_instanced(input: I) {}"));
        assert!(has_skinning("@vertex fn vertex_skinned(input: SkinnedInput) -> Out {}"));
        assert!(!has_skinning("@vertex fn vertex_instanced(input: I) {}"));
        assert_eq!(
            draws_sprites("@vertex fn vertex_instanced(i: I) {}\n@vertex fn vertex(@builtin(vertex_index) v: u32) {}"),
            Some(true)
        );
    }

    #[test]
    fn reads_the_bounds_margin_a_shader_declares() {
        assert_eq!(bounds_margin("const bounds_margin = 0.0;"), Some(0.0));
        assert_eq!(bounds_margin("struct S { a: f32 };\n  const bounds_margin: f32 = 0.25f; // poses"), Some(0.25));
        assert_eq!(bounds_margin("const bounds_margin=2;"), Some(2.0));
        assert_eq!(bounds_margin("// const bounds_margin = 1.0;\n"), None);
        assert_eq!(bounds_margin("const bounds_margins = 1.0;"), None);
        assert_eq!(bounds_margin("const bounds_margin = -1.0;"), None);
        assert_eq!(bounds_margin("const bounds_margin = 1.0 / 0.0;"), None);
        assert_eq!(bounds_margin("@vertex fn vertex() {}"), None);
    }
}
