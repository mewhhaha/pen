// Mesh and material assets, and the store that loads assets by kind and key:
// on demand for what a frame draws, ahead of need for the catalog (a few at a
// time, behind anything asked for), each once, keeping what it last loaded.
// Files are read and decoded by the loader's threads (loader.rs); what they
// bring is made into GPU assets on the thread that submits frames.
use std::collections::{HashMap, HashSet, VecDeque};

use anyhow::{Context, Result, anyhow, bail, ensure};
use pen_protocol::GameEvent;
#[cfg(feature = "mesh-json")]
use serde::Deserialize;
use serde_json::Value;

#[cfg(feature = "mesh-json")]
use crate::animation::{Clip, JointJson, NodeJson, RigJson};
use crate::animation::{Rig, read_rig, write_rig};
use crate::culling::Sphere;
use crate::loader::{Job, JobQueue, Priority};
use crate::meshlet_dag::{DagClusterGpu, MeshletDagMesh};
use crate::meshlets::{MeshletGpu, MeshletMesh};
use crate::shader::Variants;

mod instances;
mod layout;
mod packed;
mod precision;
#[cfg(feature = "mesh-json")]
mod recipe;
pub(crate) use instances::MeshInstances;

/// A sprite shader is WGSL like a shader, compiled for the sprite pass.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum AssetKind {
    Mesh,
    Material,
    Shader,
    SpriteShader,
    Texture,
}

impl AssetKind {
    const ALL: [AssetKind; 5] =
        [AssetKind::Mesh, AssetKind::Material, AssetKind::Shader, AssetKind::SpriteShader, AssetKind::Texture];

    /// The kind called `name`, as [`AssetKind::name`] says them.
    pub fn named(name: &str) -> Option<AssetKind> {
        AssetKind::ALL.into_iter().find(|kind| kind.name() == name)
    }

    pub fn name(self) -> &'static str {
        match self {
            AssetKind::Mesh => "mesh",
            AssetKind::Material => "material",
            AssetKind::Shader => "shader",
            AssetKind::SpriteShader => "spriteShader",
            AssetKind::Texture => "texture",
        }
    }
}

pub(crate) struct Mesh {
    pub vertices: Vec<f32>,
    /// Its triangles, then each simpler level of detail's.
    pub indices: Vec<u32>,
    /// A sphere holding its vertices, which frames cull its draws by.
    pub bounds: Sphere,
    /// Its levels of detail, the whole mesh first: simpler triangles over
    /// the same vertices, for draws far enough away that the difference is
    /// smaller than a pixel.
    pub lods: Vec<Lod>,
    /// An explicit JSON list (even empty), or an already packed mesh.
    /// Shipping must preserve its authored detail instead of simplifying it.
    pub authored_lods: bool,
    /// A skinned mesh's joints and weights and its rig.
    pub skin: Option<Skin>,
    /// Immutable, shader-owned records for repeated geometry.
    pub instances: Option<MeshInstances>,
    /// Opt-in fractional precision for shipping positions and normals.
    pub precision: Option<u8>,
    /// Each vertex's tangent (`MESH_TANGENT_FLOATS` floats: xyz and a
    /// handedness of -1 or 1), a stream of its own beside the vertices.
    pub tangents: Option<Vec<f32>>,
    /// Blendshape / morph target vertex deltas (position + normal per target per vertex).
    pub morphs: Option<MorphTargets>,
    /// Optional secondary UV set (`TEXCOORD_1`) retained from mesh JSON.
    pub uvs1: Option<Vec<[f32; 2]>>,
    /// Optional per-vertex linear RGBA colors (`COLOR_0`) retained from mesh JSON.
    pub colors: Option<Vec<[f32; 4]>>,
    /// Pre-baked GPU meshlets carried in packaged `PMSH` binaries (`MESH_MESHLETS`).
    pub meshlets: Option<MeshletMesh>,
    /// Pre-baked continuous LOD Cluster DAG carried in packaged `PMSH` binaries (`MESH_MESHLETS`).
    pub meshlet_dag: Option<MeshletDagMesh>,
}

/// Morph targets for a mesh: `targets` blendshapes, each storing
/// `[dx, dy, dz, dnx, dny, dnz]` for every vertex (target-major order).
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct MorphTargets {
    pub targets: u32,
    pub deltas: Vec<f32>,
}

/// Maximum number of morph targets per mesh.
pub(crate) const MAX_MORPH_TARGETS: usize = 256;
/// Floats per vertex per morph target: position delta (3) + normal delta (3).
pub(crate) const MESH_MORPH_FLOATS: usize = 6;

/// Up to four joints (indices into the rig's joints) per vertex, and how
/// much each moves it; the weights of a vertex add up to 1.
pub(crate) struct Skin {
    pub joints: Vec<[u16; 4]>,
    pub weights: Vec<[f32; 4]>,
    pub rig: Rig,
}

/// A level of detail: its triangles' indices in the mesh's index array, and
/// how far (in the mesh's units) its surface may stray from the whole mesh's.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Lod {
    pub first: u32,
    pub count: u32,
    pub error: f32,
}

/// The most levels of detail a mesh has, the whole mesh among them.
pub(crate) const MAX_LODS: usize = 4;

// position3, normal3, UV2, optional shader attributes2 (location 8).
pub(crate) const MESH_VERTEX_FLOATS: usize = 10;
// An optional tangent stream (location 11): xyz and the handedness w.
pub(crate) const MESH_TANGENT_FLOATS: usize = 4;

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Material {
    pub shader: String,
    pub texture: Option<String>,
    /// Optional normal map, sampled as linear RGB data.
    pub normal_texture: Option<String>,
    /// Catalog material key whose field replaces the normal map at binding 3.
    pub field_source: Option<String>,
    /// Optional third image the shader reads at binding 4: an impostor
    /// outline atlas, an indexed atlas's palette or a surface's detail map.
    pub layer_texture: Option<String>,
    /// Optional packed linear ORM texture at binding 5 (R = occlusion, G = roughness, B = metallic).
    pub orm_texture: Option<String>,
    /// Optional sRGB emissive texture (bound at binding 4 when `layer_texture` is absent).
    pub emissive_texture: Option<String>,
    /// Optional UV transform (`KHR_texture_transform`: offset, scale, rotation).
    pub uv_transform: UvTransform,
    /// Indexed color/coverage palette with octahedral two-channel normals
    /// (atlasEncoding "indexed-oct"), rather than "rgba".
    pub indexed: bool,
    /// Shader data that may vary per instance without splitting a draw batch.
    pub instance_parameters: Option<[f64; 4]>,
    pub color: [f64; 4],
    /// Optional diffuse bounce RGB tint for GPU ray-tracing TLAS / DDGI probes when the material's
    /// visual color lives in textures or custom shaders rather than `color`.
    pub bounce_color: Option<[f64; 3]>,
    /// "lit" rather than "unlit".
    pub lit: bool,
    /// Blend shader-provided coverage even when the material color is opaque.
    pub blend: bool,
    /// Discard coverage below this value and write surviving pixels to depth.
    pub alpha_cutoff: f64,
    /// Overlay materials draw over the scene: at full strength where nothing
    /// hides them and dimmed where the scene is in front, so outlines read in
    /// depth.
    pub overlay: bool,
    /// The frame's aberration splits this material's colors on screen.
    pub aberration: bool,
    /// Sprite pass over the processed scene, before camera effects and UI.
    pub scene_filter: bool,
    /// The frame's decals lie on this material's surfaces.
    pub decals: bool,
    /// Its opaque surfaces are diffused on screen after the scene draws, as skin
    /// is (subsurface.rs). Part of the render state: it stamps a stencil mark.
    pub subsurface: bool,
    /// A lit, opaque material casts a shadow unless this is false.
    pub shadow: bool,
    /// Whether opaque draws participate in static ray-tracing TLAS and thin G-buffer passes
    /// (set to false for custom vertex-animated meshes whose rest pose diverges from rendered pose).
    pub raytrace: bool,
    /// The richer lobes: clear coat, sheen, anisotropy, transmission and
    /// volume, specular and emissive strength. Part of the render state.
    /// Boxed: the loader's messages carry materials, and a material this big
    /// would make its variants differ in size past what clippy accepts.
    pub surface: Box<Surface>,
}

/// A material's `surface` block, as the draw uniform's last five `vec4f`s
/// hold it (`Surface::vectors`; docs/materials.md): the factors of the glTF
/// extensions KHR_materials_clearcoat, sheen, anisotropy, transmission,
/// volume, ior and specular, and KHR_materials_emissive_strength. A material
/// without the block has `Surface::default()`, which leaves every lobe off.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Surface {
    pub clearcoat: f32,
    pub clearcoat_roughness: f32,
    pub sheen_color: [f32; 3],
    pub sheen_roughness: f32,
    pub anisotropy: f32,
    /// Radians.
    pub anisotropy_rotation: f32,
    pub transmission: f32,
    pub ior: f32,
    /// In model units; 0 is thin-walled.
    pub thickness: f32,
    pub attenuation_color: [f32; 3],
    /// In model units; 0 is infinite.
    pub attenuation_distance: f32,
    pub specular: f32,
    pub specular_color: [f32; 3],
    pub emissive_strength: f32,
    pub clearcoat_texture: Option<String>,
    pub clearcoat_roughness_texture: Option<String>,
    pub clearcoat_normal_texture: Option<String>,
    pub sheen_color_texture: Option<String>,
    pub sheen_roughness_texture: Option<String>,
    pub anisotropy_texture: Option<String>,
    pub transmission_texture: Option<String>,
    pub thickness_texture: Option<String>,
    pub specular_texture: Option<String>,
    pub specular_color_texture: Option<String>,
    /// KHR_materials_iridescence thin-film interference parameters.
    pub iridescence: f32,
    pub iridescence_ior: f32,
    pub iridescence_thickness_min: f32,
    pub iridescence_thickness_max: f32,
    pub iridescence_texture: Option<String>,
    /// KHR_materials_dispersion chromatic aberration dispersion (Abbe number reciprocal).
    pub dispersion: f32,
    /// Optional baked lightmap irradiance texture (sampled with `TEXCOORD_1`) and directional/shadowmask map.
    pub lightmap_texture: Option<String>,
    pub lightmap_dir_texture: Option<String>,
}

impl Default for Surface {
    fn default() -> Self {
        Surface {
            clearcoat: 0.0,
            clearcoat_roughness: 0.0,
            sheen_color: [0.0; 3],
            sheen_roughness: 0.0,
            anisotropy: 0.0,
            anisotropy_rotation: 0.0,
            transmission: 0.0,
            ior: 1.5,
            thickness: 0.0,
            attenuation_color: [1.0; 3],
            attenuation_distance: 0.0,
            specular: 1.0,
            specular_color: [1.0; 3],
            emissive_strength: 1.0,
            clearcoat_texture: None,
            clearcoat_roughness_texture: None,
            clearcoat_normal_texture: None,
            sheen_color_texture: None,
            sheen_roughness_texture: None,
            anisotropy_texture: None,
            transmission_texture: None,
            thickness_texture: None,
            specular_texture: None,
            specular_color_texture: None,
            iridescence: 0.0,
            iridescence_ior: 1.3,
            iridescence_thickness_min: 100.0,
            iridescence_thickness_max: 400.0,
            iridescence_texture: None,
            dispersion: 0.0,
            lightmap_texture: None,
            lightmap_dir_texture: None,
        }
    }
}

/// glTF `KHR_texture_transform` parameters applied to material UVs.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct UvTransform {
    pub offset: [f32; 2],
    pub scale: [f32; 2],
    pub rotation: f32,
}

impl Default for UvTransform {
    fn default() -> Self {
        Self { offset: [0.0, 0.0], scale: [1.0, 1.0], rotation: 0.0 }
    }
}

impl UvTransform {
    /// Packs `[offset.x, offset.y, scale.x, scale.y, cos(rot), sin(rot), orm, emissive]`.
    pub fn vectors(&self, orm_present: f32, emissive_present: f32) -> [f32; 8] {
        [
            self.offset[0],
            self.offset[1],
            self.scale[0],
            self.scale[1],
            self.rotation.cos(),
            self.rotation.sin(),
            orm_present,
            emissive_present,
        ]
    }

    fn parse(value: Option<&Value>) -> Result<Self> {
        let Some(value) = value else { return Ok(Self::default()) };
        if value.is_null() {
            return Ok(Self::default());
        }
        let Some(object) = value.as_object() else { bail!("material uvTransform must be an object") };
        for key in object.keys() {
            ensure!(matches!(key.as_str(), "offset" | "scale" | "rotation"), "unknown uvTransform key: {key}");
        }
        let pair = |field: &str, default: [f32; 2]| -> Result<[f32; 2]> {
            match object.get(field) {
                None | Some(Value::Null) => Ok(default),
                Some(raw) => {
                    let vals = numbers(Some(raw), field)?;
                    ensure!(vals.len() == 2, "material uvTransform.{field} must have two finite numbers");
                    #[allow(clippy::cast_possible_truncation, reason = "finite f32 shader parameter")]
                    Ok([vals[0] as f32, vals[1] as f32])
                }
            }
        };
        let rotation = match object.get("rotation") {
            None | Some(Value::Null) => 0.0,
            Some(Value::Number(n)) if n.as_f64().is_some_and(f64::is_finite) => {
                #[allow(clippy::cast_possible_truncation, reason = "finite f32 shader parameter")]
                {
                    n.as_f64().unwrap() as f32
                }
            }
            Some(_) => bail!("material uvTransform.rotation must be a finite number"),
        };
        Ok(Self { offset: pair("offset", [0.0, 0.0])?, scale: pair("scale", [1.0, 1.0])?, rotation })
    }
}

/// The draw uniform's floats for the surface block: five `vec4f`s.
pub(crate) const SURFACE_FLOATS: usize = 20;
/// Additional draw uniform floats for UV transform, PBR map flags, atlas/texture flags,
/// and iridescence parameters: four `vec4f`s.
pub(crate) const MAPS_FLOATS: usize = 16;

impl Surface {
    /// The five `vec4f`s of the draw uniform's `surface` array:
    /// (clearcoat, clearcoat roughness, sheen roughness, anisotropy),
    /// (sheen color, anisotropy rotation), (transmission, ior, thickness,
    /// attenuation distance), (attenuation color, specular) and (specular
    /// color, emissive strength).
    pub fn vectors(&self) -> [f32; SURFACE_FLOATS] {
        let [sheen_r, sheen_g, sheen_b] = self.sheen_color;
        let [attenuation_r, attenuation_g, attenuation_b] = self.attenuation_color;
        let [specular_r, specular_g, specular_b] = self.specular_color;
        [
            self.clearcoat,
            self.clearcoat_roughness,
            self.sheen_roughness,
            self.anisotropy,
            sheen_r,
            sheen_g,
            sheen_b,
            self.anisotropy_rotation,
            self.transmission,
            self.ior,
            self.thickness,
            self.attenuation_distance,
            attenuation_r,
            attenuation_g,
            attenuation_b,
            self.specular,
            specular_r,
            specular_g,
            specular_b,
            self.emissive_strength,
        ]
    }

    /// The block of a material's JSON: every key optional, the rest as
    /// `Surface::default()`, and none but these.
    fn parse(value: Option<&Value>) -> Result<Surface> {
        const KEYS: [&str; 32] = [
            "clearcoat",
            "clearcoatRoughness",
            "clearcoatTexture",
            "clearcoatRoughnessTexture",
            "clearcoatNormalTexture",
            "sheenColor",
            "sheenRoughness",
            "sheenColorTexture",
            "sheenRoughnessTexture",
            "anisotropy",
            "anisotropyRotation",
            "anisotropyTexture",
            "transmission",
            "transmissionTexture",
            "ior",
            "thickness",
            "thicknessTexture",
            "attenuationColor",
            "attenuationDistance",
            "specular",
            "specularColor",
            "specularTexture",
            "specularColorTexture",
            "emissiveStrength",
            "iridescence",
            "iridescenceIor",
            "iridescenceThicknessMin",
            "iridescenceThicknessMax",
            "iridescenceTexture",
            "dispersion",
            "lightmapTexture",
            "lightmapDirTexture",
        ];
        let block = match value {
            None | Some(Value::Null) => return Ok(Surface::default()),
            Some(Value::Object(block)) => block,
            Some(_) => bail!("material surface must be an object"),
        };
        if let Some(unknown) = block.keys().find(|key| !KEYS.contains(&key.as_str())) {
            bail!("material surface has no {unknown}");
        }
        let tex_key = |key: &str| -> Result<Option<String>> {
            match block.get(key) {
                None | Some(Value::Null) => Ok(None),
                Some(v) => v
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .map(|s| Some(s.to_owned()))
                    .ok_or_else(|| anyhow!("material surface {key} must be a non-empty key")),
            }
        };
        let float32 = f64::from(f32::MAX);
        let range = |least: f64, most: f64| {
            if most == float32 && least == -float32 {
                "finite".to_owned()
            } else if most == float32 {
                format!("at least {least}")
            } else {
                format!("from {least} to {most}")
            }
        };
        // Held to the range, and to the float32 the uniform holds.
        #[allow(clippy::cast_possible_truncation, reason = "within float32's range, as the range says")]
        let number = |key: &str, default: f32, least: f64, most: f64| -> Result<f32> {
            match block.get(key) {
                None => Ok(default),
                Some(value) => value
                    .as_f64()
                    .filter(|value| (least..=most).contains(value))
                    .map(|value| value as f32)
                    .ok_or_else(|| anyhow!("material surface {key} must be a number {}", range(least, most))),
            }
        };
        #[allow(clippy::cast_possible_truncation, reason = "within float32's range, as the range says")]
        let channels = |key: &str, default: f32, most: f64| -> Result<[f32; 3]> {
            let Some(value) = block.get(key) else { return Ok([default; 3]) };
            let invalid = || anyhow!("material surface {key} must be three numbers {}", range(0.0, most));
            let values = value.as_array().filter(|values| values.len() == 3).ok_or_else(invalid)?;
            let mut out = [0.0; 3];
            for (out, value) in out.iter_mut().zip(values) {
                *out = value.as_f64().filter(|value| (0.0..=most).contains(value)).ok_or_else(invalid)? as f32;
            }
            Ok(out)
        };
        let defaults = Surface::default();
        Ok(Surface {
            clearcoat: number("clearcoat", defaults.clearcoat, 0.0, 1.0)?,
            clearcoat_roughness: number("clearcoatRoughness", defaults.clearcoat_roughness, 0.0, 1.0)?,
            sheen_color: channels("sheenColor", 0.0, 1.0)?,
            sheen_roughness: number("sheenRoughness", defaults.sheen_roughness, 0.0, 1.0)?,
            anisotropy: number("anisotropy", defaults.anisotropy, -1.0, 1.0)?,
            anisotropy_rotation: number("anisotropyRotation", defaults.anisotropy_rotation, -float32, float32)?,
            transmission: number("transmission", defaults.transmission, 0.0, 1.0)?,
            ior: number("ior", defaults.ior, 1.0, float32)?,
            thickness: number("thickness", defaults.thickness, 0.0, float32)?,
            attenuation_color: channels("attenuationColor", 1.0, 1.0)?,
            attenuation_distance: number("attenuationDistance", defaults.attenuation_distance, 0.0, float32)?,
            specular: number("specular", defaults.specular, 0.0, float32)?,
            specular_color: channels("specularColor", 1.0, float32)?,
            emissive_strength: number("emissiveStrength", defaults.emissive_strength, 0.0, float32)?,
            clearcoat_texture: tex_key("clearcoatTexture")?,
            clearcoat_roughness_texture: tex_key("clearcoatRoughnessTexture")?,
            clearcoat_normal_texture: tex_key("clearcoatNormalTexture")?,
            sheen_color_texture: tex_key("sheenColorTexture")?,
            sheen_roughness_texture: tex_key("sheenRoughnessTexture")?,
            anisotropy_texture: tex_key("anisotropyTexture")?,
            transmission_texture: tex_key("transmissionTexture")?,
            thickness_texture: tex_key("thicknessTexture")?,
            specular_texture: tex_key("specularTexture")?,
            specular_color_texture: tex_key("specularColorTexture")?,
            iridescence: number("iridescence", defaults.iridescence, 0.0, 1.0)?,
            iridescence_ior: number("iridescenceIor", defaults.iridescence_ior, 1.0, float32)?,
            iridescence_thickness_min: number(
                "iridescenceThicknessMin",
                defaults.iridescence_thickness_min,
                0.0,
                float32,
            )?,
            iridescence_thickness_max: number(
                "iridescenceThicknessMax",
                defaults.iridescence_thickness_max,
                0.0,
                float32,
            )?,
            iridescence_texture: tex_key("iridescenceTexture")?,
            dispersion: number("dispersion", defaults.dispersion, 0.0, float32)?,
            lightmap_texture: tex_key("lightmapTexture")?,
            lightmap_dir_texture: tex_key("lightmapDirTexture")?,
        })
    }
}

impl Material {
    /// Everything but the instance parameters, which may differ between
    /// draws that share one instanced batch.
    pub fn state_key(&self) -> String {
        let mut state = self.clone();
        state.instance_parameters = None;
        format!("{state:?}")
    }

    /// Opaque: not an overlay, not blended, with an opaque color and not
    /// transmissive: a transmissive surface draws among the translucent ones,
    /// as it reads the opaque picture behind it, whatever its alpha.
    pub fn opaque(&self) -> bool {
        !self.overlay && !self.blend && self.color[3] == 1.0 && self.surface.transmission <= 0.0
    }

    pub fn casts_shadow(&self) -> bool {
        self.opaque() && self.lit && self.shadow
    }

    /// Which of its shader's pipelines it draws with: opaque, alone,
    /// instanced or skinned; translucent; or as an overlay, dimmed and at
    /// full strength.
    pub fn variants(&self) -> Variants {
        if self.overlay {
            Variants::OCCLUDED | Variants::VISIBLE
        } else if self.opaque() {
            Variants::OPAQUE | Variants::INSTANCED | Variants::SKINNED | Variants::PERSISTENT
        } else {
            Variants::TRANSLUCENT
        }
    }
}

/// The binary mesh's first bytes; mesh JSON starts with `{` or whitespace.
const MESH_MAGIC: &[u8; 4] = b"PMSH";
const MESH_VERSION: u8 = 1;
// Flags: per-vertex shader attributes follow the UVs; indices are 16 bits;
// simpler levels of detail follow the indices.
const MESH_ATTRIBUTES: u8 = 1;
const MESH_SHORT_INDICES: u8 = 2;
// Flags: a skin follows the indices (and any levels of detail), each
// vertex's joints (four u16s) and weights (four f32s), then its rig
// (`animation::write_rig`); simpler levels of detail follow the indices.
const MESH_SKIN: u8 = 4;
const MESH_LODS: u8 = 8;
const MESH_INSTANCES: u8 = 16;
// Flag: each vertex's tangent (four f32s) follows the vertices.
const MESH_TANGENTS: u8 = 32;
// Flag: morph target count (u32) + targets * vertices * 6 f32s follow LODs.
const MESH_MORPHS: u8 = 64;
// Flag: pre-baked GPU meshlets and/or continuous LOD Cluster DAG follow LODs.
const MESH_MESHLETS: u8 = 128;
const MESHLET_SUB_CLUSTERS: u32 = 1;
const MESHLET_SUB_DAG: u32 = 2;
const MESH_HEADER: usize = 16;

#[cfg(feature = "mesh-json")]
#[derive(Deserialize)]
struct MorphTargetArrays {
    positions: Vec<f32>,
    #[serde(default)]
    normals: Option<Vec<f32>>,
}

/// A mesh as its JSON has it: flat arrays, three or two numbers a vertex,
/// and any simpler levels of detail over the same vertices.
#[cfg(feature = "mesh-json")]
#[derive(Deserialize)]
struct MeshArrays {
    #[serde(default)]
    precision: Option<u8>,
    positions: Vec<f32>,
    normals: Vec<f32>,
    uvs: Vec<f32>,
    #[serde(default)]
    attributes: Option<Vec<f32>>,
    indices: Vec<u32>,
    /// A skinned mesh's four joints and weights per vertex, and its rig.
    #[serde(default)]
    joints: Option<Vec<u16>>,
    #[serde(default)]
    weights: Option<Vec<f32>>,
    #[serde(default)]
    skeleton: Option<Vec<NodeJson>>,
    #[serde(default)]
    skin: Option<Vec<JointJson>>,
    #[serde(default)]
    clips: Option<Vec<Clip>>,
    #[serde(default)]
    lods: Option<Vec<LodArrays>>,
    #[serde(default)]
    instances: Option<MeshInstances>,
    /// Four numbers a vertex: a tangent's xyz and its handedness, the sign
    /// of the bitangent (cross(normal, tangent) * w).
    #[serde(default)]
    tangents: Option<Vec<f32>>,
    #[serde(default)]
    uvs1: Option<Vec<f32>>,
    #[serde(default)]
    colors: Option<Vec<f32>>,
    #[serde(default)]
    morphs: Option<Vec<MorphTargetArrays>>,
}

#[cfg(feature = "mesh-json")]
#[derive(Deserialize)]
struct LodArrays {
    error: f32,
    indices: Vec<u32>,
}

/// A mesh asset: its JSON, or the binary form `pack_mesh` makes of it.
pub(crate) fn parse_mesh(bytes: &[u8]) -> Result<Mesh> {
    #[cfg(feature = "mesh-json")]
    if bytes.starts_with(b"PMRP") {
        return parse_mesh(&packed::decode_recipe(bytes)?);
    }
    if bytes.starts_with(MESH_MAGIC) {
        return unpack_mesh(bytes);
    }
    #[cfg(not(feature = "mesh-json"))]
    bail!("use a host built with mesh-json for unpacked JSON or recipe meshes");
    #[cfg(feature = "mesh-json")]
    parse_mesh_json(bytes)
}

#[cfg(feature = "mesh-json")]
fn parse_mesh_json(bytes: &[u8]) -> Result<Mesh> {
    mesh_from_arrays(serde_json::from_slice(bytes).map_err(|error| anyhow!("mesh JSON: {error}"))?)
}

/// The browser loader shares a thread with input and painting. Release it
/// between decompression, parsing and short batches of instance generation.
pub(crate) async fn load_mesh(bytes: &[u8]) -> Result<Mesh> {
    #[cfg(all(target_arch = "wasm32", feature = "mesh-json"))]
    if !bytes.starts_with(MESH_MAGIC) {
        use crate::platform::{Clock, yield_now};
        let decoded;
        let json = if bytes.starts_with(b"PMRP") {
            decoded = packed::decode_recipe(bytes)?;
            yield_now().await;
            decoded.as_slice()
        } else {
            bytes
        };
        let mut arrays: MeshArrays = serde_json::from_slice(json).map_err(|error| anyhow!("mesh JSON: {error}"))?;
        if let Some(instances) = &mut arrays.instances
            && let Some(recipe) = instances.recipe.take()
        {
            instances.check_recipe_input()?;
            yield_now().await;
            let mut state = recipe.start()?;
            let mut clock = Clock::new();
            while !recipe.advance(&mut state)? {
                if clock.now() >= 0.003 {
                    yield_now().await;
                    clock = Clock::new();
                }
            }
            instances.data = state.output;
        }
        return mesh_from_arrays(arrays);
    }
    parse_mesh(bytes)
}

#[cfg(feature = "mesh-json")]
fn mesh_from_arrays(arrays: MeshArrays) -> Result<Mesh> {
    let MeshArrays {
        precision,
        positions,
        normals,
        uvs,
        attributes,
        indices,
        lods,
        joints,
        weights,
        skeleton,
        skin,
        clips,
        instances,
        tangents,
        uvs1,
        colors,
        morphs,
    } = arrays;
    let count = positions.len() / 3;
    ensure!(
        positions.len() % 3 == 0
            && normals.len() == positions.len()
            && uvs.len() == count * 2
            && uvs1.as_ref().is_none_or(|u| u.len() == count * 2 && u.iter().all(|v| v.is_finite()))
            && colors.as_ref().is_none_or(|c| c.len() == count * 4 && c.iter().all(|v| v.is_finite()))
            && attributes.as_ref().is_none_or(|attributes| attributes.len() == count * 2),
        "mesh requires matching position/normal/UV vertices and triangle indices"
    );
    let mut vertices = Vec::with_capacity(count * MESH_VERTEX_FLOATS);
    for index in 0..count {
        vertices.extend_from_slice(&positions[index * 3..index * 3 + 3]);
        vertices.extend_from_slice(&normals[index * 3..index * 3 + 3]);
        vertices.extend_from_slice(&uvs[index * 2..index * 2 + 2]);
        match (&attributes, &uvs1) {
            (Some(attributes), _) => vertices.extend_from_slice(&attributes[index * 2..index * 2 + 2]),
            (None, Some(u1)) => vertices.extend_from_slice(&u1[index * 2..index * 2 + 2]),
            (None, None) => vertices.extend([0.0, 0.0]),
        }
    }
    let skin = match (joints, weights, skeleton, skin) {
        (None, None, None, None) => None,
        (Some(joints), Some(weights), Some(skeleton), Some(skin)) => {
            ensure!(
                joints.len() == count * 4 && weights.len() == count * 4,
                "a skinned mesh needs four joints and weights a vertex"
            );
            let rig = Rig::from_json(RigJson { skeleton, skin, clips: clips.unwrap_or_default() })?;
            Some(Skin { joints: joints.as_chunks::<4>().0.to_vec(), weights: weights.as_chunks::<4>().0.to_vec(), rig })
        }
        _ => bail!("a skinned mesh needs joints, weights, a skeleton and a skin"),
    };
    let authored_lods = lods.is_some();
    let lods: Vec<(f32, Vec<u32>)> = lods.unwrap_or_default().into_iter().map(|lod| (lod.error, lod.indices)).collect();
    let mut mesh = checked_mesh(vertices, indices, &lods, skin)?;
    if let Some(bits) = precision {
        ensure!((16..=23).contains(&bits), "mesh precision must be 16..23 fraction bits");
    }
    mesh.precision = precision;
    mesh.authored_lods = authored_lods;
    mesh.set_instances(instances)?;
    mesh.set_tangents(tangents)?;
    let morphs = match morphs {
        None => None,
        Some(list) if list.is_empty() => None,
        Some(list) => {
            ensure!(list.len() <= MAX_MORPH_TARGETS, "mesh has more than {MAX_MORPH_TARGETS} morph targets");
            let mut deltas = Vec::with_capacity(list.len() * count * MESH_MORPH_FLOATS);
            for target in list {
                ensure!(
                    target.positions.len() == count * 3 && target.normals.as_ref().is_none_or(|n| n.len() == count * 3),
                    "morph target needs three position (and optional normal) deltas per vertex"
                );
                let normals = target.normals.as_deref();
                for v in 0..count {
                    deltas.extend_from_slice(&target.positions[v * 3..v * 3 + 3]);
                    match normals {
                        Some(n) => deltas.extend_from_slice(&n[v * 3..v * 3 + 3]),
                        None => deltas.extend([0.0, 0.0, 0.0]),
                    }
                }
            }
            Some(MorphTargets { targets: u32::try_from(deltas.len() / (count * MESH_MORPH_FLOATS))?, deltas })
        }
    };
    mesh.set_morphs(morphs)?;
    mesh.uvs1 = uvs1.map(|u| u.as_chunks::<2>().0.to_vec());
    mesh.colors = colors.map(|c| c.as_chunks::<4>().0.to_vec());
    Ok(mesh)
}

/// A mesh file's bounds (JSON or packed): its vertices' least and greatest
/// coordinates.
pub fn mesh_bounds(bytes: &[u8]) -> Result<([f32; 3], [f32; 3])> {
    let mesh = parse_mesh(bytes)?;
    if let Some(instances) = &mesh.instances {
        return Ok((instances.min, instances.max));
    }
    let mut bounds = ([f32::INFINITY; 3], [f32::NEG_INFINITY; 3]);
    for vertex in mesh.vertices.as_chunks::<MESH_VERTEX_FLOATS>().0 {
        for (axis, &coordinate) in vertex[..3].iter().enumerate() {
            bounds.0[axis] = bounds.0[axis].min(coordinate);
            bounds.1[axis] = bounds.1[axis].max(coordinate);
        }
    }
    Ok(bounds)
}

/// Describes an index range to append to the mesh's contiguous index buffer.
pub(crate) fn push_lod(lods: &mut Vec<Lod>, first: usize, count: usize, error: f32) -> Result<()> {
    ensure!(lods.len() < MAX_LODS, "mesh has more than {} levels of detail", MAX_LODS);
    ensure!(
        error.is_finite() && error >= lods.last().map_or(0.0, |lod| lod.error) && count != 0 && count.is_multiple_of(3),
        "mesh level of detail requires triangles and a finite error no smaller than the last's"
    );
    ensure!(
        first.checked_add(count).is_some_and(|end| u32::try_from(end).is_ok()),
        "mesh has more indices than a u32 counts"
    );
    lods.push(Lod { first: u32::try_from(first)?, count: u32::try_from(count)?, error });
    Ok(())
}

#[cfg_attr(not(feature = "mesh-json"), allow(dead_code))]
fn checked_mesh(
    vertices: Vec<f32>,
    mut indices: Vec<u32>,
    simpler: &[(f32, Vec<u32>)],
    skin: Option<Skin>,
) -> Result<Mesh> {
    let mut lods = Vec::with_capacity(1 + simpler.len().min(MAX_LODS - 1));
    push_lod(&mut lods, 0, indices.len(), 0.0)?;
    for (error, lod) in simpler {
        push_lod(&mut lods, indices.len(), lod.len(), *error)?;
        indices.extend_from_slice(lod);
    }
    checked_mesh_parts(vertices, indices, lods, skin)
}

/// Checks the shared vertex and skin data after the LOD ranges are validated.
fn checked_mesh_parts(vertices: Vec<f32>, indices: Vec<u32>, lods: Vec<Lod>, skin: Option<Skin>) -> Result<Mesh> {
    let bounds = Sphere::around(&vertices, MESH_VERTEX_FLOATS);
    let authored_lods = lods.len() > 1;
    let mut mesh = Mesh {
        vertices,
        indices,
        bounds,
        lods,
        authored_lods,
        skin,
        instances: None,
        precision: None,
        tangents: None,
        morphs: None,
        uvs1: None,
        colors: None,
        meshlets: None,
        meshlet_dag: None,
    };
    let count = mesh.vertices.len() / MESH_VERTEX_FLOATS;
    ensure!(count != 0, "mesh requires matching position/normal/UV vertices and triangle indices");
    ensure!(mesh.indices.iter().all(|&index| (index as usize) < count), "mesh index is outside its vertex array");
    ensure!(mesh.vertices.iter().all(|value| value.is_finite()), "mesh coordinates exceed float32 range");
    for vertex in mesh.vertices.as_chunks::<MESH_VERTEX_FLOATS>().0 {
        ensure!(valid_normal(&vertex[3..6]), "mesh normal must be nonzero");
    }
    if let Some(skin) = &mut mesh.skin {
        let joints = skin.rig.joints.len();
        ensure!(
            skin.joints.iter().flatten().all(|&joint| usize::from(joint) < joints),
            "a vertex's joint must be one of its skin's"
        );
        // Each vertex's weights, made to add up to 1 if they are not near it
        // (so that packing a mesh again changes nothing).
        for weights in &mut skin.weights {
            let total: f32 = weights.iter().sum();
            ensure!(
                weights.iter().all(|weight| weight.is_finite() && *weight >= 0.0) && total > 0.0,
                "a vertex's weights must be finite, not negative, and some of them more than 0"
            );
            if (total - 1.0).abs() > 1e-5 {
                for weight in weights.iter_mut() {
                    *weight /= total;
                }
            }
        }
    }
    Ok(mesh)
}

fn valid_normal(normal: &[f32]) -> bool {
    normal.iter().map(|&value| f64::from(value).powi(2)).sum::<f64>().sqrt() >= 1e-8
}

impl Mesh {
    /// Gives the mesh its tangents: four finite numbers for each vertex, or
    /// none.
    pub(crate) fn set_tangents(&mut self, tangents: Option<Vec<f32>>) -> Result<()> {
        if let Some(tangents) = &tangents {
            ensure!(
                tangents.len() == self.vertices.len() / MESH_VERTEX_FLOATS * MESH_TANGENT_FLOATS,
                "mesh tangents need four numbers a vertex"
            );
            ensure!(tangents.iter().all(|value| value.is_finite()), "mesh tangents must be finite float32 values");
        }
        self.tangents = tangents;
        Ok(())
    }

    pub(crate) fn set_morphs(&mut self, morphs: Option<MorphTargets>) -> Result<()> {
        if let Some(morphs) = &morphs {
            let count = self.vertices.len() / MESH_VERTEX_FLOATS;
            ensure!(
                (1..=MAX_MORPH_TARGETS).contains(&(morphs.targets as usize)),
                "mesh morph target count must be 1..={MAX_MORPH_TARGETS}"
            );
            ensure!(
                morphs.deltas.len() == morphs.targets as usize * count * MESH_MORPH_FLOATS,
                "mesh morph deltas must provide 6 floats per target per vertex"
            );
            ensure!(morphs.deltas.iter().all(|v| v.is_finite()), "mesh morph deltas must be finite float32 values");
        }
        self.morphs = morphs;
        Ok(())
    }

    pub(crate) fn set_baked_meshlets(
        &mut self,
        meshlets: Option<MeshletMesh>,
        dag: Option<MeshletDagMesh>,
    ) -> Result<()> {
        if meshlets.is_some() || dag.is_some() {
            ensure!(
                self.skin.is_none() && self.morphs.is_none() && self.instances.is_none(),
                "baked meshlets require a static unskinned, non-morphed, non-instanced mesh"
            );
        }
        let vertex_count = self.vertices.len() / MESH_VERTEX_FLOATS;
        if let Some(ml) = &meshlets {
            ensure!(ml.meshlets.len() > 1, "baked meshlets must contain more than one cluster");
            ensure!(ml.indices.len().is_multiple_of(3), "baked meshlet index count must be a multiple of 3");
            ensure!(
                ml.indices.iter().all(|&index| (index as usize) < vertex_count),
                "baked meshlet index is outside the mesh vertex array"
            );
            for cluster in &ml.meshlets {
                ensure!(
                    cluster.sphere.iter().all(|v| v.is_finite())
                        && cluster.sphere[3] >= 0.0
                        && cluster.cone_axis_cutoff.iter().all(|v| v.is_finite()),
                    "baked meshlet bounds must be finite"
                );
                let first = cluster.counts[0] as usize;
                let count = cluster.counts[1] as usize;
                let tris = cluster.counts[3] as usize;
                ensure!(
                    count == tris.saturating_mul(3)
                        && first.checked_add(count).is_some_and(|end| end <= ml.indices.len()),
                    "baked meshlet index range is out of bounds"
                );
            }
        }
        if let Some(dag) = &dag {
            ensure!(
                dag.level_count > 1
                    && dag.clusters.len() > 1
                    && dag.leaf_cluster_count > 0
                    && (dag.leaf_cluster_count as usize) <= dag.clusters.len()
                    && dag.root_cluster_count > 0
                    && (dag.root_cluster_count as usize) <= dag.clusters.len(),
                "baked meshlet DAG header counts are invalid"
            );
            ensure!(dag.indices.len().is_multiple_of(3), "baked meshlet DAG index count must be a multiple of 3");
            ensure!(
                dag.indices.iter().all(|&index| (index as usize) < vertex_count),
                "baked meshlet DAG index is outside the mesh vertex array"
            );
            for cluster in &dag.clusters {
                ensure!(
                    cluster.bounds_sphere.iter().all(|v| v.is_finite())
                        && cluster.bounds_sphere[3] >= 0.0
                        && cluster.cone_axis_cutoff.iter().all(|v| v.is_finite())
                        && cluster.lod_sphere.iter().all(|v| v.is_finite())
                        && cluster.lod_sphere[3] >= 0.0
                        && cluster.parent_sphere.iter().all(|v| v.is_finite())
                        && cluster.parent_sphere[3] >= 0.0
                        && cluster.errors.iter().all(|v| v.is_finite()),
                    "baked meshlet DAG cluster bounds must be finite"
                );
                let first = cluster.counts[0] as usize;
                let count = cluster.counts[1] as usize;
                let tris = cluster.counts[3] as usize;
                ensure!(
                    count == tris.saturating_mul(3)
                        && first.checked_add(count).is_some_and(|end| end <= dag.indices.len()),
                    "baked meshlet DAG cluster index range is out of bounds"
                );
            }
        }
        self.meshlets = meshlets;
        self.meshlet_dag = dag;
        Ok(())
    }
}

/// The compact binary form of a mesh asset (JSON, or already binary), which
/// the renderer reads in place of its JSON under the same key: "PMSH",
/// version 1 (or its losslessly compressed version-2 wrapper), flags (1: shader attributes, 2: 16-bit indices, 4: a skin,
/// 8: simpler levels of detail, 16: persistent instances, 32: tangents), two zero bytes, then the vertex and index
/// counts (u32s), each vertex's position, normal, UV and, flagged,
/// attributes (f32s); flagged, each vertex's tangent (four f32s); and the indices; flagged, then the count of simpler
/// levels (u32), each one's index count (u32) and error (f32), and their
/// indices; flagged, a skinned mesh's each vertex's joints (u16s) and
/// weights (f32s) and its rig; or persistent instance count, min/max bounds,
/// and 20 f32s per record. All little-endian.
pub fn pack_mesh(bytes: &[u8]) -> Result<Vec<u8>> {
    let mut mesh = parse_mesh(bytes)?;
    quantize_mesh(&mut mesh);
    pack(&mesh)
}

/// Applies the author’s precision setting before generating any derived geometry.
pub(crate) fn quantize_mesh(mesh: &mut Mesh) {
    #[cfg(feature = "mesh-json")]
    let has_recipe = mesh.instances.as_ref().is_some_and(|instances| instances.recipe.is_some());
    #[cfg(not(feature = "mesh-json"))]
    let has_recipe = false;
    if let Some(bits) = mesh.precision.take().filter(|&bits| bits < 23)
        && !has_recipe
    {
        precision::reduce(mesh, bits);
    }
}

#[cfg(feature = "simplify")]
pub(crate) fn is_packed_mesh(bytes: &[u8]) -> Result<bool> {
    if !bytes.starts_with(MESH_MAGIC) {
        return Ok(false);
    }
    packed::validate_layout(bytes)?;
    Ok(true)
}

pub(crate) fn pack(mesh: &Mesh) -> Result<Vec<u8>> {
    #[cfg(feature = "mesh-json")]
    if mesh.instances.as_ref().is_some_and(|instances| instances.recipe.is_some()) {
        return packed::encode_recipe(mesh);
    }
    packed::encode(pack_uncompressed(mesh)?)
}

fn pack_uncompressed(mesh: &Mesh) -> Result<Vec<u8>> {
    let count = mesh.vertices.len() / MESH_VERTEX_FLOATS;
    let vertices = mesh.vertices.as_chunks::<MESH_VERTEX_FLOATS>().0;
    let attributes = vertices.iter().any(|vertex| vertex[8] != 0.0 || vertex[9] != 0.0);
    let short = count <= usize::from(u16::MAX) + 1;
    let lods = mesh.lods.len() > 1;
    let has_meshlets = mesh.meshlets.is_some() || mesh.meshlet_dag.is_some();
    if has_meshlets {
        ensure!(
            mesh.skin.is_none() && mesh.morphs.is_none() && mesh.instances.is_none(),
            "baked meshlets cannot be packed with skinning, morphs, or persistent instances"
        );
    }
    let floats = if attributes { MESH_VERTEX_FLOATS } else { MESH_VERTEX_FLOATS - 2 };
    let mut packed =
        Vec::with_capacity(MESH_HEADER + count * floats * 4 + mesh.indices.len() * if short { 2 } else { 4 });
    packed.extend_from_slice(MESH_MAGIC);
    packed.extend([
        MESH_VERSION,
        if attributes { MESH_ATTRIBUTES } else { 0 }
            | if short { MESH_SHORT_INDICES } else { 0 }
            | if mesh.skin.is_some() { MESH_SKIN } else { 0 }
            | if lods { MESH_LODS } else { 0 }
            | if mesh.instances.is_some() { MESH_INSTANCES } else { 0 }
            | if mesh.tangents.is_some() { MESH_TANGENTS } else { 0 }
            | if mesh.morphs.is_some() { MESH_MORPHS } else { 0 }
            | if has_meshlets { MESH_MESHLETS } else { 0 },
        0,
        0,
    ]);
    packed.extend(u32::try_from(count).context("mesh has more vertices than a u32 counts")?.to_le_bytes());
    packed.extend(mesh.lods[0].count.to_le_bytes());
    for vertex in vertices {
        for value in &vertex[..floats] {
            packed.extend(value.to_le_bytes());
        }
    }
    let write = |packed: &mut Vec<u8>, indices: &[u32]| -> Result<()> {
        for &index in indices {
            if short {
                packed.extend(u16::try_from(index)?.to_le_bytes());
            } else {
                packed.extend(index.to_le_bytes());
            }
        }
        Ok(())
    };
    for value in mesh.tangents.iter().flatten() {
        packed.extend(value.to_le_bytes());
    }
    let whole = mesh.lods[0];
    write(&mut packed, &mesh.indices[whole.first as usize..(whole.first + whole.count) as usize])?;
    if lods {
        packed.extend(u32::try_from(mesh.lods.len() - 1)?.to_le_bytes());
        for lod in &mesh.lods[1..] {
            packed.extend(lod.count.to_le_bytes());
            packed.extend(lod.error.to_le_bytes());
        }
        for lod in &mesh.lods[1..] {
            write(&mut packed, &mesh.indices[lod.first as usize..(lod.first + lod.count) as usize])?;
        }
    }
    if let Some(morphs) = &mesh.morphs {
        packed.extend(morphs.targets.to_le_bytes());
        for value in &morphs.deltas {
            packed.extend(value.to_le_bytes());
        }
    }
    if let Some(skin) = &mesh.skin {
        for (joints, weights) in skin.joints.iter().zip(&skin.weights) {
            packed.extend(joints.iter().flat_map(|joint| joint.to_le_bytes()));
            packed.extend(weights.iter().flat_map(|weight| weight.to_le_bytes()));
        }
        write_rig(&skin.rig, &mut packed);
    }
    if let Some(instances) = &mesh.instances {
        instances.write(&mut packed)?;
    }
    if has_meshlets {
        let subflags = if mesh.meshlets.is_some() { MESHLET_SUB_CLUSTERS } else { 0 }
            | if mesh.meshlet_dag.is_some() { MESHLET_SUB_DAG } else { 0 };
        packed.extend(subflags.to_le_bytes());
        if let Some(ml) = &mesh.meshlets {
            packed.extend(u32::try_from(ml.meshlets.len())?.to_le_bytes());
            packed.extend(u32::try_from(ml.indices.len())?.to_le_bytes());
            packed.extend_from_slice(bytemuck::cast_slice(&ml.meshlets));
            write(&mut packed, &ml.indices)?;
        }
        if let Some(dag) = &mesh.meshlet_dag {
            packed.extend(u32::try_from(dag.clusters.len())?.to_le_bytes());
            packed.extend(u32::try_from(dag.indices.len())?.to_le_bytes());
            packed.extend(dag.level_count.to_le_bytes());
            packed.extend(dag.leaf_cluster_count.to_le_bytes());
            packed.extend(dag.root_cluster_count.to_le_bytes());
            packed.extend_from_slice(bytemuck::cast_slice(&dag.clusters));
            write(&mut packed, &dag.indices)?;
        }
    }
    Ok(packed)
}

fn unpack_mesh(bytes: &[u8]) -> Result<Mesh> {
    let (decoded, layout) = packed::decode(bytes)?;
    let bytes = decoded.as_ref();
    let mut vertices = Vec::with_capacity(layout.vertices.count * MESH_VERTEX_FLOATS);
    for vertex in bytes[layout.vertices.range()].chunks_exact(layout.vertices.stride) {
        vertices.extend(vertex.as_chunks::<4>().0.iter().map(|&value| f32::from_le_bytes(value)));
        if layout.vertices.stride < MESH_VERTEX_FLOATS * 4 {
            vertices.extend([0.0, 0.0]);
        }
    }
    let read_indices = |block: &layout::Block| {
        bytes[block.range()].chunks_exact(block.stride).map(|index| match index {
            [a, b] => u32::from(u16::from_le_bytes([*a, *b])),
            _ => u32::from_le_bytes(index.try_into().expect("checked index width")),
        })
    };
    let mut lods = Vec::with_capacity(1 + layout.lods.len());
    let mut total = 0;
    for (error, block) in
        std::iter::once((0.0, &layout.indices)).chain(layout.lods.iter().map(|(error, block)| (*error, block)))
    {
        push_lod(&mut lods, total, block.count, error)?;
        total += block.count;
    }
    let mut indices = Vec::with_capacity(total);
    indices.extend(read_indices(&layout.indices));
    for (_, block) in &layout.lods {
        indices.extend(read_indices(block));
    }
    let skin = if let Some((records, rig)) = &layout.skin {
        let (mut joints, mut weights) = (Vec::with_capacity(records.count), Vec::with_capacity(records.count));
        for vertex in bytes[records.range()].chunks_exact(records.stride) {
            let half = |at: usize| u16::from_le_bytes([vertex[at], vertex[at + 1]]);
            let float = |at: usize| f32::from_le_bytes(vertex[at..at + 4].try_into().unwrap());
            joints.push([half(0), half(2), half(4), half(6)]);
            weights.push([float(8), float(12), float(16), float(20)]);
        }
        Some(Skin { joints, weights, rig: read_rig(&bytes[rig.clone()])? })
    } else {
        None
    };
    let tangents = layout.tangents.as_ref().map(|block| {
        bytes[block.range()].as_chunks::<4>().0.iter().map(|&value| f32::from_le_bytes(value)).collect::<Vec<_>>()
    });
    let morphs = layout.morphs.as_ref().map(|(targets, block)| {
        let deltas =
            bytes[block.range()].as_chunks::<4>().0.iter().map(|&value| f32::from_le_bytes(value)).collect::<Vec<_>>();
        MorphTargets { targets: *targets, deltas }
    });
    let mut mesh = checked_mesh_parts(vertices, indices, lods, skin)?;
    mesh.authored_lods = true;
    mesh.set_instances(layout.instances.as_ref().map(|layout| MeshInstances::read(bytes, layout)).transpose()?)?;
    mesh.set_tangents(tangents)?;
    mesh.set_morphs(morphs)?;
    if let Some(ml_layout) = &layout.meshlets {
        let baked_ml = ml_layout.meshlets.as_ref().map(|(records, idx_block)| {
            let meshlets: Vec<MeshletGpu> = bytes[records.range()]
                .chunks_exact(records.stride)
                .map(bytemuck::pod_read_unaligned::<MeshletGpu>)
                .collect();
            MeshletMesh { meshlets, indices: read_indices(idx_block).collect() }
        });
        let baked_dag = ml_layout.dag.as_ref().map(|dag| {
            let clusters: Vec<DagClusterGpu> = bytes[dag.clusters.range()]
                .chunks_exact(dag.clusters.stride)
                .map(bytemuck::pod_read_unaligned::<DagClusterGpu>)
                .collect();
            MeshletDagMesh {
                clusters,
                indices: read_indices(&dag.indices).collect(),
                level_count: dag.level_count,
                leaf_cluster_count: dag.leaf_cluster_count,
                root_cluster_count: dag.root_cluster_count,
            }
        });
        mesh.set_baked_meshlets(baked_ml, baked_dag)?;
    }
    Ok(mesh)
}

pub(crate) fn parse_material(bytes: &[u8]) -> Result<Material> {
    let material = json_record(bytes)?;
    let optional_key = |field: &str| -> Result<Option<String>> {
        match material.get(field) {
            None | Some(Value::Null) => Ok(None),
            value => asset_key(value, field).map(Some),
        }
    };
    let shader = asset_key(material.get("shader"), "shader")?;
    let texture = optional_key("texture")?;
    let normal_texture = optional_key("normalTexture")?;
    let field_source = optional_key("fieldSource")?;
    if let Some(key) = &field_source {
        validate_asset_key(key)?;
    }
    let layer_texture = optional_key("layerTexture")?;
    let orm_texture = optional_key("ormTexture")?;
    let emissive_texture = optional_key("emissiveTexture")?;
    let uv_transform = UvTransform::parse(material.get("uvTransform"))?;
    let color = numbers(material.get("color"), "color")?;
    let bounce_color = match material.get("bounceColor") {
        None | Some(Value::Null) => None,
        value => {
            let rgb = numbers(value, "bounceColor")?;
            ensure!(
                rgb.len() == 3 && rgb.iter().all(|&channel| (0.0..=10.0).contains(&channel)),
                "material bounceColor must be three 0..10 channels"
            );
            Some([rgb[0], rgb[1], rgb[2]])
        }
    };
    let instance_parameters = match material.get("instanceParameters") {
        None | Some(Value::Null) => None,
        value => {
            let parameters = numbers(value, "instanceParameters")?;
            ensure!(
                parameters.len() == 4 && parameters.iter().all(|&value| value.abs() <= f64::from(f32::MAX)),
                "material instanceParameters must be four finite float32 values"
            );
            Some([parameters[0], parameters[1], parameters[2], parameters[3]])
        }
    };
    let indexed = match material.get("atlasEncoding") {
        None => false,
        Some(Value::String(encoding)) if encoding == "rgba" => false,
        Some(Value::String(encoding)) if encoding == "indexed-oct" => true,
        Some(_) => bail!("material atlasEncoding must be rgba or indexed-oct"),
    };
    ensure!(
        !indexed || (texture.is_some() && normal_texture.is_some() && layer_texture.is_some()),
        "indexed-oct material requires index, normal, and palette textures"
    );
    // Alpha below 1 makes a translucent material, blended over the scene.
    ensure!(
        color.len() == 4 && color.iter().all(|channel| (0.0..=1.0).contains(channel)) && color[3] != 0.0,
        "material color must be four 0..1 channels with a nonzero alpha"
    );
    let lit = match material.get("lighting") {
        Some(Value::String(lighting)) if lighting == "lit" => true,
        Some(Value::String(lighting)) if lighting == "unlit" => false,
        _ => bail!("material lighting must be lit or unlit"),
    };
    let flag = |field: &str, missing: bool| -> Result<bool> {
        match material.get(field) {
            None => Ok(missing),
            Some(Value::Bool(value)) => Ok(*value),
            Some(_) => bail!("material {field} must be a boolean"),
        }
    };
    let overlay = flag("overlay", false)?;
    let blend = flag("blend", false)?;
    let aberration = flag("aberration", false)?;
    let scene_filter = flag("scene_filter", false)?;
    let decals = flag("decals", false)?;
    let subsurface = flag("subsurface", false)?;
    let shadow = flag("shadow", true)?;
    let raytrace = flag("raytrace", true)?;
    let alpha_cutoff = match material.get("alphaCutoff") {
        None => 0.0,
        Some(Value::Number(number)) if number.as_f64().is_some_and(|value| (0.0..=1.0).contains(&value)) => {
            number.as_f64().unwrap()
        }
        Some(_) => bail!("material alphaCutoff must be a finite 0..1 number"),
    };
    Ok(Material {
        shader,
        texture,
        normal_texture,
        field_source,
        layer_texture,
        orm_texture,
        emissive_texture,
        uv_transform,
        indexed,
        instance_parameters,
        color: [color[0], color[1], color[2], color[3]],
        bounce_color,
        lit,
        blend,
        alpha_cutoff,
        overlay,
        aberration,
        scene_filter,
        decals,
        subsurface,
        shadow,
        raytrace,
        surface: Box::new(Surface::parse(material.get("surface"))?),
    })
}

fn json_record(bytes: &[u8]) -> Result<serde_json::Map<String, Value>> {
    let text = std::str::from_utf8(bytes)?;
    match serde_json::from_str(text)? {
        Value::Object(record) => Ok(record),
        _ => bail!("asset JSON must be an object"),
    }
}

fn numbers(value: Option<&Value>, field: &str) -> Result<Vec<f64>> {
    let invalid = || anyhow!("asset {field} must be an array of finite numbers");
    let entries = value.and_then(Value::as_array).ok_or_else(invalid)?;
    entries.iter().map(|entry| entry.as_f64().filter(|value| value.is_finite()).ok_or_else(invalid)).collect()
}

fn asset_key(value: Option<&Value>, field: &str) -> Result<String> {
    match value {
        Some(Value::String(key)) if !key.is_empty() => Ok(key.clone()),
        _ => bail!("material {field} must be an asset key"),
    }
}

/// Asset keys are relative paths that cannot leave the asset root.
pub fn validate_asset_key(key: &str) -> Result<()> {
    ensure!(
        !(key.is_empty()
            || key.starts_with('/')
            || key.contains('\\')
            || key.split('/').any(|part| part.is_empty() || part == "..")),
        "asset key must stay inside assets: {key}"
    );
    Ok(())
}

// Browser jobs wait on multiplexed HTTP requests. Allow more of them to
// overlap while still bounding background work ahead of on-demand loads.
#[cfg(target_arch = "wasm32")]
const PREFETCHING: usize = 32;
#[cfg(not(target_arch = "wasm32"))]
const PREFETCHING: usize = 4;

pub(crate) struct Slot<T> {
    pub kind: AssetKind,
    pub key: String,
    pub revision: u64,
    pub current: Option<T>,
    /// Waiting in the prefetch queue.
    queued: bool,
    /// Loads of it under way.
    loading: u32,
    /// Its last load failed, and it has nothing to show.
    failed: bool,
    /// Frame number on which this slot was last resolved or published.
    pub last_used: u64,
    /// Estimated GPU memory footprint (bytes) of `current`.
    pub gpu_bytes: u64,
}

/// The assets by kind and key; each slot's index is its ID, which stays.
pub(crate) struct AssetStore<T> {
    pub slots: Vec<Slot<T>>,
    /// Slot IDs by kind (`AssetKind as usize`) and key.
    ids: [HashMap<String, usize>; 5],
    queue: VecDeque<usize>,
    ahead: usize,
    jobs: JobQueue,
    /// AssetReady and AssetFailed events for the game.
    pub events: Vec<GameEvent>,
    /// When (renderer seconds) an asset last arrived.
    pub arrived: f64,
}

impl<T> AssetStore<T> {
    pub fn new(jobs: JobQueue) -> Self {
        Self {
            slots: Vec::new(),
            ids: Default::default(),
            queue: VecDeque::new(),
            ahead: 0,
            jobs,
            events: Vec::new(),
            arrived: 0.0,
        }
    }

    fn slot_for(&mut self, kind: AssetKind, key: &str) -> Result<usize> {
        if let Some(&id) = self.ids[kind as usize].get(key) {
            return Ok(id);
        }
        validate_asset_key(key)?;
        let id = self.slots.len();
        self.slots.push(Slot {
            kind,
            key: key.to_owned(),
            revision: 0,
            current: None,
            queued: false,
            loading: 0,
            failed: false,
            last_used: 0,
            gpu_bytes: 0,
        });
        self.ids[kind as usize].insert(key.to_owned(), id);
        Ok(id)
    }

    fn load(&mut self, id: usize, early: bool) {
        let slot = &mut self.slots[id];
        slot.revision += 1;
        slot.loading += 1;
        let job = Job::Load { slot: id, kind: slot.kind, key: slot.key.clone(), revision: slot.revision, early };
        self.jobs.push(job, if early { Priority::Background } else { Priority::Urgent });
    }

    // Starts queued prefetches while fewer than `PREFETCHING` are under way.
    fn pump(&mut self) {
        while self.ahead < PREFETCHING {
            let Some(id) = self.queue.pop_front() else { break };
            if !self.slots[id].queued {
                continue;
            }
            self.slots[id].queued = false;
            self.ahead += 1;
            self.load(id, true);
        }
    }

    /// The asset's slot, loading it at once if it is not yet.
    pub fn get(&mut self, kind: AssetKind, key: &str) -> Result<usize> {
        let id = self.slot_for(kind, key)?;
        let slot = &mut self.slots[id];
        if slot.revision == 0 || slot.queued {
            slot.queued = false;
            self.load(id, false);
        }
        Ok(id)
    }

    /// The slot of the asset of `kind` and `key`, if anything asked for it.
    pub fn id(&self, kind: AssetKind, key: &str) -> Option<usize> {
        self.ids[kind as usize].get(key).copied()
    }

    pub fn current(&self, id: usize) -> Option<&T> {
        self.slots[id].current.as_ref()
    }

    pub fn current_mut(&mut self, id: usize) -> Option<&mut T> {
        self.slots[id].current.as_mut()
    }

    /// Records that slot `id` was used on `frame`.
    pub fn touch(&mut self, id: usize, frame: u64) {
        self.slots[id].last_used = frame;
    }

    /// Updates the GPU memory footprint tracked for slot `id`.
    pub fn set_gpu_bytes(&mut self, id: usize, bytes: u64) {
        self.slots[id].gpu_bytes = bytes;
    }

    /// Total GPU bytes across all resident slots.
    pub fn total_gpu_bytes(&self) -> u64 {
        self.slots.iter().filter(|slot| slot.current.is_some()).map(|slot| slot.gpu_bytes).sum()
    }

    /// Whether slot `id` has a resident asset and no in-flight or queued load.
    pub fn can_evict(&self, id: usize) -> bool {
        let slot = &self.slots[id];
        slot.current.is_some() && slot.loading == 0 && !slot.queued
    }

    /// Evicts slot `id` if idle, returning its GPU asset to retire and resetting
    /// the slot so future `get` calls transparently reload it on demand.
    #[must_use]
    pub fn evict_slot(&mut self, id: usize) -> Option<T> {
        if !self.can_evict(id) {
            return None;
        }
        let slot = &mut self.slots[id];
        slot.revision = 0;
        slot.failed = false;
        slot.gpu_bytes = 0;
        slot.current.take()
    }

    /// Loads the asset ahead of need, behind anything asked for with `get`.
    pub fn prefetch(&mut self, kind: AssetKind, key: &str) -> Result<()> {
        let id = self.slot_for(kind, key)?;
        let slot = &mut self.slots[id];
        if slot.revision > 0 || slot.queued {
            return Ok(());
        }
        slot.queued = true;
        self.queue.push_back(id);
        self.pump();
        Ok(())
    }

    /// Whether the asset has nothing to show yet but is on its way.
    pub fn loading(&self, id: usize) -> bool {
        let slot = &self.slots[id];
        slot.current.is_none() && !slot.failed && (slot.queued || slot.loading > 0 || slot.revision == 0)
    }

    /// Where the asset of `kind` and `key` stands, as the dev tools say it
    /// (`pen_protocol::devtools_asset_state`), and its revision.
    pub fn standing(&self, kind: AssetKind, key: &str) -> (u32, u64) {
        use pen_protocol::devtools_asset_state::{FAILED, LOADING, READY, UNUSED};
        let Some(&id) = self.ids[kind as usize].get(key) else { return (UNUSED, 0) };
        let slot = &self.slots[id];
        let state = if slot.current.is_some() {
            READY
        } else if slot.failed {
            FAILED
        } else if slot.revision == 0 && !slot.queued {
            UNUSED
        } else {
            LOADING
        };
        (state, slot.revision)
    }

    /// Loads under way (prefetches still queued aside).
    pub fn in_flight(&self) -> usize {
        self.slots.iter().map(|slot| slot.loading as usize).sum()
    }

    /// Whether the asset of `kind` and `key` is loading (false if nothing asked for it).
    pub fn loading_key(&self, kind: AssetKind, key: &str) -> bool {
        self.ids[kind as usize].get(key).is_some_and(|&id| self.loading(id))
    }

    /// Loads again every asset of the changed `keys`, of whatever kind, that
    /// was loaded or asked for; one still queued to prefetch reads the new
    /// file when its turn comes. Each keeps what it has until its new
    /// revision is ready, and keeps it if that fails.
    pub fn reload(&mut self, keys: &[String]) {
        // A KTX2 variant's file stands for the texture's key.
        let variants: Vec<String> = keys.iter().filter_map(|key| pen_texture::ktx2::variant_of(key)).collect();
        let changed: HashSet<&str> = keys.iter().chain(&variants).map(String::as_str).collect();
        for key in changed {
            for kind in AssetKind::ALL {
                let Some(&id) = self.ids[kind as usize].get(key) else { continue };
                let slot = &self.slots[id];
                if slot.revision > 0 && !slot.queued {
                    self.load(id, false);
                }
            }
        }
    }

    pub fn reload_all(&mut self) {
        for id in 0..self.slots.len() {
            let slot = &self.slots[id];
            if slot.revision > 0 && !slot.queued {
                self.load(id, false);
            }
        }
    }

    /// Ends load `revision` of slot `id`: publishes what it prepared, or
    /// reports why it failed. Returns the asset a newer revision replaced,
    /// for the caller to let go of what depends on it.
    #[must_use]
    pub fn finish(
        &mut self,
        id: usize,
        revision: u64,
        early: bool,
        prepared: Result<T, String>,
        now: f64,
    ) -> Option<T> {
        let mut previous = None;
        let slot = &mut self.slots[id];
        match prepared {
            Err(message) => {
                if revision == slot.revision {
                    slot.failed = slot.current.is_none();
                    self.events.push(GameEvent::AssetFailed {
                        key: slot.key.clone(),
                        kind: slot.kind.name().to_owned(),
                        revision,
                        message,
                    });
                }
            }
            Ok(prepared) => {
                // A load a newer one overtook is dropped.
                if revision == slot.revision {
                    previous = slot.current.replace(prepared);
                    slot.failed = false;
                    self.events.push(GameEvent::AssetReady {
                        key: slot.key.clone(),
                        kind: slot.kind.name().to_owned(),
                        revision,
                    });
                    self.arrived = now;
                }
            }
        }
        slot.loading -= 1;
        if early {
            self.ahead -= 1;
            self.pump();
        }
        previous
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn meshes_and_materials_reject_malformed_assets() {
        let mesh =
            br#"{"positions":[0,0,0,1,0,0,0,1,0],"normals":[0,0,1,0,0,1,0,0,1],"uvs":[0,0,1,0,0,1],"indices":[0,1,2]}"#;
        let parsed = parse_mesh(mesh).unwrap();
        assert_eq!(parsed.vertices.len(), 3 * MESH_VERTEX_FLOATS);
        assert_eq!(parsed.indices, [0, 1, 2]);
        let outside =
            br#"{"positions":[0,0,0,1,0,0,0,1,0],"normals":[0,0,1,0,0,1,0,0,1],"uvs":[0,0,1,0,0,1],"indices":[0,1,3]}"#;
        assert!(parse_mesh(outside).is_err());
        assert!(parse_mesh(b"[]").is_err());
        assert!(parse_mesh(br#"{"positions":[0,0,0],"normals":[0,0,1],"uvs":[0,0],"indices":[0,0,0.5]}"#).is_err());

        let material = parse_material(br#"{"shader":"scene.wgsl","color":[1,1,1,1],"lighting":"lit"}"#).unwrap();
        assert!(material.opaque() && material.shadow && material.lit);
        assert!(parse_material(br#"{"shader":"scene.wgsl","color":[1,1,1,0],"lighting":"lit"}"#).is_err());
        assert!(parse_material(br#"{"shader":"scene.wgsl","color":[1,1,1,1],"lighting":"glow"}"#).is_err());
        assert!(
            parse_material(br#"{"shader":"s.wgsl","texture":"a","color":[1,1,1,1],"lighting":"lit","atlasEncoding":"indexed-oct"}"#)
                .is_err()
        );
        assert!(validate_asset_key("a/../b").is_err());
        assert!(validate_asset_key("a//b").is_err());
        assert!(validate_asset_key("a/b.png").is_ok());
    }

    #[test]
    fn the_subsurface_flag_is_render_state_and_its_own_boolean() {
        let state = |extra: &str| {
            let json = format!(r#"{{"shader":"s.wgsl","color":[1,1,1,1],"lighting":"lit"{extra}}}"#);
            parse_material(json.as_bytes()).map(|material| (material.subsurface, material.state_key()))
        };
        let (plain, plain_state) = state("").unwrap();
        assert!(!plain, "off unless asked for");
        let (skin, skin_state) = state(r#","subsurface":true"#).unwrap();
        assert!(skin);
        assert_ne!(plain_state, skin_state, "a stencil mark of its own: draws of the two never share a batch");
        assert_eq!(plain_state, state(r#","subsurface":false"#).unwrap().1);
        assert!(
            state(r#","subsurface":1"#).is_err_and(|error| error.to_string().contains("subsurface must be a boolean"))
        );
        // It leaves the other marks and where the material draws alone.
        let skin =
            parse_material(br#"{"shader":"s.wgsl","color":[1,1,1,1],"lighting":"lit","subsurface":true}"#).unwrap();
        assert!(skin.opaque() && skin.casts_shadow() && !skin.aberration && !skin.decals);
    }

    fn material_with(surface: &str) -> Result<Material> {
        parse_material(
            format!(r#"{{"shader":"s.wgsl","color":[1,1,1,1],"lighting":"lit","surface":{surface}}}"#).as_bytes(),
        )
    }

    #[test]
    fn a_material_without_a_surface_block_has_its_lobes_off() {
        let plain = parse_material(br#"{"shader":"s.wgsl","color":[1,1,1,1],"lighting":"lit"}"#).unwrap();
        assert_eq!(*plain.surface, Surface::default());
        // The documented defaults: ior 1.5, full specular, white colours, strength 1, the rest 0.
        assert_eq!(
            plain.surface.vectors(),
            [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.5, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0]
        );
        // An empty block and a null one say the same.
        assert_eq!(*material_with("{}").unwrap().surface, Surface::default());
        assert_eq!(*material_with("null").unwrap().surface, Surface::default());
        assert!(plain.opaque() && plain.casts_shadow());
    }

    #[test]
    fn the_surface_block_fills_the_five_vectors_in_the_documented_order() {
        let material = material_with(
            r#"{"clearcoat":0.25,"clearcoatRoughness":0.125,"sheenColor":[0.5,0.25,0.75],"sheenRoughness":0.375,
                "anisotropy":-0.5,"anisotropyRotation":1.5,"transmission":0.0,"ior":1.75,"thickness":2.5,
                "attenuationColor":[0.9,0.8,0.7],"attenuationDistance":4.0,"specular":0.5,
                "specularColor":[2.0,0.5,0.25],"emissiveStrength":3.0}"#,
        )
        .unwrap();
        let v = material.surface.vectors();
        assert_eq!(v[0..4], [0.25, 0.125, 0.375, -0.5], "clearcoat, its roughness, sheen roughness, anisotropy");
        assert_eq!(v[4..8], [0.5, 0.25, 0.75, 1.5], "sheen colour and the anisotropy's rotation");
        assert_eq!(v[8..12], [0.0, 1.75, 2.5, 4.0], "transmission, ior, thickness, attenuation distance");
        assert_eq!(v[12..16], [0.9f32, 0.8, 0.7, 0.5], "attenuation colour and specular");
        assert_eq!(v[16..20], [2.0, 0.5, 0.25, 3.0], "specular colour and emissive strength");
        // Keys left out keep their defaults, one by one.
        let partly = material_with(r#"{"clearcoat":1.0}"#).unwrap().surface.vectors();
        let mut expected = Surface::default().vectors();
        expected[0] = 1.0;
        assert_eq!(partly, expected);
    }

    #[test]
    fn the_surface_block_is_checked() {
        for (surface, said) in [
            (r#"{"clearcoat":1.5}"#, "clearcoat"),
            (r#"{"clearcoatRoughness":-0.1}"#, "clearcoatRoughness"),
            (r#"{"sheenColor":[1,1]}"#, "sheenColor"),
            (r#"{"sheenColor":[1,1,2]}"#, "sheenColor"),
            (r#"{"anisotropy":1.5}"#, "anisotropy"),
            (r#"{"transmission":2}"#, "transmission"),
            (r#"{"ior":0.5}"#, "ior"),
            (r#"{"thickness":-1}"#, "thickness"),
            (r#"{"attenuationDistance":-1}"#, "attenuationDistance"),
            (r#"{"attenuationColor":[0,0,"x"]}"#, "attenuationColor"),
            (r#"{"specular":-1}"#, "specular"),
            (r#"{"specularColor":[-1,0,0]}"#, "specularColor"),
            (r#"{"emissiveStrength":"high"}"#, "emissiveStrength"),
            (r#"{"anisotropyRotation":1e300}"#, "anisotropyRotation"),
            // A key it has no lobe for, a misspelt one among them.
            (r#"{"clearcoatRoughnes":0.5}"#, "clearcoatRoughnes"),
            (r#"[0.5]"#, "an object"),
        ] {
            let error = format!("{:#}", material_with(surface).unwrap_err());
            assert!(error.contains(said), "{surface}: {error}");
        }
    }

    #[test]
    fn a_surface_is_part_of_the_render_state_but_instance_parameters_are_not() {
        let state = |surface: &str, parameters: &str| {
            let json = format!(
                r#"{{"shader":"s.wgsl","color":[1,1,1,1],"lighting":"lit","instanceParameters":{parameters}{surface}}}"#
            );
            parse_material(json.as_bytes()).unwrap().state_key()
        };
        let plain = state("", "[0,0,0,0]");
        assert_eq!(plain, state("", "[1,2,3,4]"), "parameters may differ inside one batch");
        assert_eq!(plain, state(r#","surface":{"clearcoat":0}"#, "[0,0,0,0]"), "a block of defaults is no block");
        assert_ne!(plain, state(r#","surface":{"clearcoat":0.5}"#, "[0,0,0,0]"));
        assert_ne!(
            state(r#","surface":{"sheenColor":[1,0,0]}"#, "[0,0,0,0]"),
            state(r#","surface":{"sheenColor":[0,1,0]}"#, "[0,0,0,0]")
        );
        assert_ne!(plain, state(r#","surface":{"ior":1.4}"#, "[0,0,0,0]"));
        assert_ne!(plain, state(r#","surface":{"emissiveStrength":2}"#, "[0,0,0,0]"));
    }

    #[test]
    fn bounce_color_parses_optionally_for_gi_albedo() {
        let plain = parse_material(br#"{"shader":"s.wgsl","color":[1,1,1,1],"lighting":"lit"}"#).unwrap();
        assert_eq!(plain.bounce_color, None);
        let tinted =
            parse_material(br#"{"shader":"s.wgsl","color":[1,1,1,1],"bounceColor":[0.85,0.45,0.2],"lighting":"lit"}"#)
                .unwrap();
        assert_eq!(tinted.bounce_color, Some([0.85, 0.45, 0.2]));
        assert!(
            parse_material(br#"{"shader":"s.wgsl","color":[1,1,1,1],"bounceColor":[1,0],"lighting":"lit"}"#).is_err()
        );
        assert!(
            parse_material(br#"{"shader":"s.wgsl","color":[1,1,1,1],"bounceColor":[-0.1,0,0],"lighting":"lit"}"#)
                .is_err()
        );
    }

    #[test]
    fn raytrace_flag_defaults_true_and_parses_bool() {
        let plain = parse_material(br#"{"shader":"s.wgsl","color":[1,1,1,1],"lighting":"lit"}"#).unwrap();
        assert!(plain.raytrace);
        let skipped =
            parse_material(br#"{"shader":"s.wgsl","color":[1,1,1,1],"lighting":"lit","raytrace":false}"#).unwrap();
        assert!(!skipped.raytrace);
        assert!(parse_material(br#"{"shader":"s.wgsl","color":[1,1,1,1],"lighting":"lit","raytrace":"no"}"#).is_err());
    }

    #[test]
    fn a_transmissive_material_draws_among_the_translucent_ones_whatever_its_alpha() {
        let glass = material_with(r#"{"transmission":0.5}"#).unwrap();
        assert_eq!(glass.color[3], 1.0);
        assert!(!glass.opaque(), "it reads the opaque picture behind it");
        assert!(!glass.casts_shadow());
        assert_eq!(glass.variants(), Variants::TRANSLUCENT);
        // Without transmission the same block stays as an opaque material was.
        let coated = material_with(r#"{"clearcoat":1,"transmission":0,"thickness":2}"#).unwrap();
        assert!(coated.opaque() && coated.casts_shadow());
        assert_eq!(coated.variants(), material_with("{}").unwrap().variants());
    }

    #[test]
    fn packed_meshes_read_as_their_json() {
        let plain =
            br#"{"positions":[0,0,0,1,0,0,0,1,0],"normals":[0,0,1,0,0,1,0,0,1],"uvs":[0,0,1,0,0,1],"indices":[0,1,2]}"#;
        let shaded = br#"{"positions":[0,0,0,1,0,0,0,1,0],"normals":[0,0,1,0,0,1,0,0,1],"uvs":[0,0,1,0,0,1],
            "attributes":[0.25,1,0,0,3,-2],"indices":[2,1,0]}"#;
        for json in [&plain[..], &shaded[..]] {
            let packed = pack_mesh(json).unwrap();
            assert!(packed.starts_with(MESH_MAGIC));
            let (from_json, from_packed) = (parse_mesh(json).unwrap(), parse_mesh(&packed).unwrap());
            assert_eq!(from_json.vertices, from_packed.vertices);
            assert_eq!(from_json.indices, from_packed.indices);
            // Packing is idempotent.
            assert_eq!(pack_mesh(&packed).unwrap(), packed);
            assert!(parse_mesh(&packed[..packed.len() - 1]).is_err());
        }
        assert_eq!(pack_mesh(plain).unwrap()[5], MESH_SHORT_INDICES);
        assert_eq!(pack_mesh(shaded).unwrap()[5], MESH_ATTRIBUTES | MESH_SHORT_INDICES);
        // An index past the vertices, and an unknown version.
        let mut packed = pack_uncompressed(&parse_mesh(plain).unwrap()).unwrap();
        let last = packed.len() - 2;
        packed[last] = 3;
        assert!(parse_mesh(&packed).is_err());
        let mut packed = pack_mesh(plain).unwrap();
        packed[4] = 255;
        assert!(parse_mesh(&packed).is_err());
    }

    /// A triangle with a tangent at each vertex, as mesh JSON.
    fn tangent_triangle() -> serde_json::Value {
        serde_json::json!({
            "positions": [0, 0, 0, 1, 0, 0, 0, 1, 0], "normals": [0, 0, 1, 0, 0, 1, 0, 0, 1],
            "uvs": [0, 0, 1, 0, 0, 1], "indices": [0, 1, 2],
            "tangents": [1, 0, 0, 1, 0.6, 0.8, 0, -1, 0, 1, 0, 1],
        })
    }

    #[test]
    fn tangents_are_four_numbers_a_vertex_and_pack_with_the_mesh() {
        let json = serde_json::to_vec(&tangent_triangle()).unwrap();
        let mesh = parse_mesh(&json).unwrap();
        assert_eq!(mesh.tangents.as_deref(), Some(&[1.0, 0.0, 0.0, 1.0, 0.6, 0.8, 0.0, -1.0, 0.0, 1.0, 0.0, 1.0][..]));
        // Meshes without them have none, and pack as they did.
        let plain =
            br#"{"positions":[0,0,0,1,0,0,0,1,0],"normals":[0,0,1,0,0,1,0,0,1],"uvs":[0,0,1,0,0,1],"indices":[0,1,2]}"#;
        assert!(parse_mesh(plain).unwrap().tangents.is_none());
        assert_eq!(pack_mesh(plain).unwrap()[5] & MESH_TANGENTS, 0);
        // The binary form carries them, exactly (a signed zero among them), and packs again as itself.
        let mut with_zero = tangent_triangle();
        with_zero["tangents"][2] = serde_json::json!(-0.0);
        let packed = pack_mesh(&serde_json::to_vec(&with_zero).unwrap()).unwrap();
        assert_eq!(packed[5] & MESH_TANGENTS, MESH_TANGENTS);
        let unpacked = parse_mesh(&packed).unwrap();
        let bits =
            |mesh: &Mesh| mesh.tangents.as_ref().unwrap().iter().map(|value| value.to_bits()).collect::<Vec<_>>();
        assert_eq!(bits(&unpacked), bits(&parse_mesh(&serde_json::to_vec(&with_zero).unwrap()).unwrap()));
        assert_eq!(unpacked.tangents.as_ref().unwrap()[2].to_bits(), (-0.0f32).to_bits());
        assert_eq!(unpacked.vertices, mesh.vertices);
        assert_eq!(pack_mesh(&packed).unwrap(), packed);
        for end in 0..packed.len() {
            assert!(parse_mesh(&packed[..end]).is_err(), "truncated at {end}");
        }
        // The flag without the stream, and the stream with a NaN, are refused.
        let mut flagged = pack_uncompressed(&parse_mesh(plain).unwrap()).unwrap();
        flagged[5] |= MESH_TANGENTS;
        assert!(parse_mesh(&flagged).is_err());
        let mut nan = pack_uncompressed(&mesh).unwrap();
        let first = MESH_HEADER + 3 * 8 * 4;
        nan[first..first + 4].copy_from_slice(&f32::NAN.to_le_bytes());
        assert!(parse_mesh(&nan).is_err());
    }

    #[test]
    fn baked_meshlets_and_dag_round_trip_bit_exactly_and_reject_corruption() {
        // 32x32 bumpy grid = 2048 triangles (>= 768 -> both meshlets and Cluster DAG).
        let side = 32u32;
        let (mut positions, mut normals, mut uvs, mut indices) = (vec![], vec![], vec![], vec![]);
        for z in 0..=side {
            for x in 0..=side {
                let (u, v) = (f64::from(x) / f64::from(side), f64::from(z) / f64::from(side));
                positions.extend([u, 0.02 * (u * 25.0).sin() * (v * 20.0).cos(), v]);
                normals.extend([0.0, 1.0, 0.0]);
                uvs.extend([u, v]);
            }
        }
        let at = |x: u32, z: u32| z * (side + 1) + x;
        for z in 0..side {
            for x in 0..side {
                indices.extend([at(x, z), at(x, z + 1), at(x + 1, z), at(x + 1, z), at(x, z + 1), at(x + 1, z + 1)]);
            }
        }
        let json = serde_json::to_vec(
            &serde_json::json!({"positions": positions, "normals": normals, "uvs": uvs, "indices": indices}),
        )
        .unwrap();
        let mut mesh = parse_mesh(&json).unwrap();
        let (ml, dag) = crate::mesh_cache::build_meshlets_and_dag(&mesh);
        assert!(ml.is_some() && dag.is_some());
        mesh.set_baked_meshlets(ml.clone(), dag.clone()).unwrap();

        let packed = pack(&mesh).unwrap();
        assert_eq!(packed[5] & MESH_MESHLETS, MESH_MESHLETS);
        let unpacked = parse_mesh(&packed).unwrap();
        assert_eq!(pack_mesh(&packed).unwrap(), packed);

        let (ml_orig, ml_back) = (ml.as_ref().unwrap(), unpacked.meshlets.as_ref().unwrap());
        assert_eq!(bytemuck::cast_slice::<_, u8>(&ml_orig.meshlets), bytemuck::cast_slice::<_, u8>(&ml_back.meshlets));
        assert_eq!(ml_orig.indices, ml_back.indices);

        let (dag_orig, dag_back) = (dag.as_ref().unwrap(), unpacked.meshlet_dag.as_ref().unwrap());
        assert_eq!(
            bytemuck::cast_slice::<_, u8>(&dag_orig.clusters),
            bytemuck::cast_slice::<_, u8>(&dag_back.clusters)
        );
        assert_eq!(dag_orig.indices, dag_back.indices);
        assert_eq!(
            (dag_orig.level_count, dag_orig.leaf_cluster_count, dag_orig.root_cluster_count),
            (dag_back.level_count, dag_back.leaf_cluster_count, dag_back.root_cluster_count)
        );

        // Truncated streams and corrupt uncompressed meshlet blocks are rejected.
        for end in [0, 16, packed.len() / 2, packed.len() - 1] {
            assert!(parse_mesh(&packed[..end]).is_err(), "truncated at {end}");
        }
        let mut raw = pack_uncompressed(&mesh).unwrap();
        let layout = layout::Layout::read(&raw).unwrap();
        let ml_start = layout.meshlets.as_ref().unwrap().meshlets.as_ref().unwrap().0.start;
        // NaN inside first MeshletGpu bounding sphere radius.
        raw[ml_start + 12..ml_start + 16].copy_from_slice(&f32::NAN.to_le_bytes());
        assert!(parse_mesh(&raw).is_err());

        // Incompatible flag combination (skin + meshlets) is rejected.
        let mut bad_flags = pack_uncompressed(&mesh).unwrap();
        bad_flags[5] |= MESH_SKIN;
        assert!(parse_mesh(&bad_flags).is_err());
    }

    #[test]
    fn tangents_that_do_not_fit_the_vertices_or_are_not_numbers_are_refused() {
        let mut json = tangent_triangle();
        json["tangents"] = serde_json::json!([1, 0, 0, 1, 0, 1, 0, 1]);
        assert!(parse_mesh(&serde_json::to_vec(&json).unwrap()).is_err(), "two vertices' worth");
        json["tangents"] = serde_json::json!([1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1]);
        assert!(parse_mesh(&serde_json::to_vec(&json).unwrap()).is_err(), "not whole");
        json["tangents"] = serde_json::json!([1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, "x"]);
        assert!(parse_mesh(&serde_json::to_vec(&json).unwrap()).is_err(), "a string");
        json["tangents"] = serde_json::json!([1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 1e60]);
        assert!(parse_mesh(&serde_json::to_vec(&json).unwrap()).is_err(), "past float32");
        // An empty list for a mesh that has vertices is wrong too; none at all is fine.
        json["tangents"] = serde_json::json!([]);
        assert!(parse_mesh(&serde_json::to_vec(&json).unwrap()).is_err());
        json.as_object_mut().unwrap().remove("tangents");
        assert!(parse_mesh(&serde_json::to_vec(&json).unwrap()).unwrap().tangents.is_none());
    }

    #[test]
    fn tangents_stay_with_levels_of_detail_and_a_skin() {
        let mut json = tangent_triangle();
        json["positions"] = serde_json::json!([0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]);
        json["normals"] = serde_json::json!([0, 0, 1].repeat(4));
        json["uvs"] = serde_json::json!([0, 0, 1, 0, 1, 1, 0, 1]);
        json["indices"] = serde_json::json!([0, 1, 2, 0, 2, 3]);
        json["tangents"] = serde_json::json!([1, 0, 0, 1].repeat(4));
        json["lods"] = serde_json::json!([{"error": 0.5, "indices": [0, 1, 2]}]);
        let packed = pack_mesh(&serde_json::to_vec(&json).unwrap()).unwrap();
        assert_eq!(packed[5] & (MESH_TANGENTS | MESH_LODS), MESH_TANGENTS | MESH_LODS);
        let mesh = parse_mesh(&packed).unwrap();
        assert_eq!((mesh.lods.len(), mesh.tangents.as_ref().map(Vec::len)), (2, Some(16)));
        assert_eq!(pack_mesh(&packed).unwrap(), packed);
        // A skinned mesh: the tangents come before its joints and weights.
        let mut skinned: serde_json::Value = serde_json::from_str(&skinned_triangle()).unwrap();
        skinned["tangents"] = tangent_triangle()["tangents"].clone();
        let packed = pack_mesh(&serde_json::to_vec(&skinned).unwrap()).unwrap();
        assert_eq!(packed[5] & (MESH_TANGENTS | MESH_SKIN), MESH_TANGENTS | MESH_SKIN);
        let mesh = parse_mesh(&packed).unwrap();
        assert_eq!(mesh.tangents.as_ref().map(Vec::len), Some(12));
        assert_eq!(mesh.skin.as_ref().unwrap().joints[1], [0, 1, 0, 0]);
        assert_eq!(pack_mesh(&packed).unwrap(), packed);
    }

    /// A triangle bound to the arm rig's two joints: JSON and its binary
    /// form read alike, rig and all.
    pub(crate) fn skinned_triangle() -> String {
        let rig = serde_json::to_value(crate::animation::tests::arm().json()).unwrap();
        let mut mesh: serde_json::Map<String, Value> = serde_json::from_str(
            r#"{"positions":[0,0,0,1,0,0,0,2,0],"normals":[0,0,1,0,0,1,0,0,1],"uvs":[0,0,1,0,0,1],"indices":[0,1,2],
                "joints":[0,0,0,0, 0,1,0,0, 1,0,0,0],"weights":[1,0,0,0, 1,1,0,0, 1,0,0,0]}"#,
        )
        .unwrap();
        mesh.extend(rig.as_object().unwrap().clone());
        serde_json::to_string(&mesh).unwrap()
    }

    #[test]
    fn skinned_meshes_pack_with_their_rig() {
        let json = skinned_triangle();
        let parsed = parse_mesh(json.as_bytes()).unwrap();
        let skin = parsed.skin.as_ref().unwrap();
        assert_eq!(skin.joints[1], [0, 1, 0, 0]);
        assert_eq!(skin.weights[1], [0.5, 0.5, 0.0, 0.0], "weights are made to add up to 1");
        assert_eq!(skin.rig.clips.len(), 2);
        let packed = pack_mesh(json.as_bytes()).unwrap();
        assert_eq!(packed[5] & MESH_SKIN, MESH_SKIN);
        let unpacked = parse_mesh(&packed).unwrap();
        let unpacked_skin = unpacked.skin.as_ref().unwrap();
        assert_eq!((&unpacked_skin.joints, &unpacked_skin.weights), (&skin.joints, &skin.weights));
        assert_eq!(unpacked_skin.rig, skin.rig);
        assert_eq!(pack_mesh(&packed).unwrap(), packed);
        assert!(parse_mesh(&packed[..packed.len() - 3]).is_err());

        // A joint past the skin, half a skin, and weights that add to 0.
        let mut broken: Value = serde_json::from_str(&json).unwrap();
        broken["joints"][0] = 2.into();
        assert!(parse_mesh(broken.to_string().as_bytes()).is_err());
        let mut broken: Value = serde_json::from_str(&json).unwrap();
        broken.as_object_mut().unwrap().remove("skin");
        assert!(parse_mesh(broken.to_string().as_bytes()).is_err());
        let mut broken: Value = serde_json::from_str(&json).unwrap();
        broken["weights"][0] = 0.into();
        assert!(parse_mesh(broken.to_string().as_bytes()).is_err());
    }

    #[test]
    fn a_meshs_bounds_hold_its_vertices() {
        let mesh =
            br#"{"positions":[0,-2,0,1,0,3,0,1,0],"normals":[0,0,1,0,0,1,0,0,1],"uvs":[0,0,1,0,0,1],"indices":[0,1,2]}"#;
        let bounds = ([0.0, -2.0, 0.0], [1.0, 1.0, 3.0]);
        assert_eq!(mesh_bounds(mesh).unwrap(), bounds);
        assert_eq!(mesh_bounds(&pack_mesh(mesh).unwrap()).unwrap(), bounds);
        assert!(mesh_bounds(b"{}").is_err());
    }

    /// A skin follows the levels of detail in the binary form, and both read
    /// back as they were.
    #[test]
    fn skins_and_levels_of_detail_pack_together() {
        let rig = serde_json::to_value(crate::animation::tests::arm().json()).unwrap();
        let mut mesh: serde_json::Map<String, Value> = serde_json::from_str(
            r#"{"positions":[0,0,0,1,0,0,1,1,0,0,1,0],"normals":[0,0,1,0,0,1,0,0,1,0,0,1],"uvs":[0,0,1,0,1,1,0,1],
                "indices":[0,1,2,0,2,3],"lods":[{"error":0.5,"indices":[0,1,2]}],
                "joints":[0,0,0,0, 0,1,0,0, 1,0,0,0, 1,0,0,0],"weights":[1,0,0,0, 1,1,0,0, 1,0,0,0, 1,0,0,0]}"#,
        )
        .unwrap();
        mesh.extend(rig.as_object().unwrap().clone());
        let json = serde_json::to_string(&mesh).unwrap();
        let parsed = parse_mesh(json.as_bytes()).unwrap();
        let packed = pack_mesh(json.as_bytes()).unwrap();
        assert_eq!(packed[5], MESH_SHORT_INDICES | MESH_SKIN | MESH_LODS);
        let unpacked = parse_mesh(&packed).unwrap();
        assert_eq!((&unpacked.indices, &unpacked.lods), (&parsed.indices, &parsed.lods));
        let (skin, unpacked_skin) = (parsed.skin.as_ref().unwrap(), unpacked.skin.as_ref().unwrap());
        assert_eq!((&unpacked_skin.joints, &unpacked_skin.weights), (&skin.joints, &skin.weights));
        assert_eq!(unpacked_skin.rig, skin.rig);
        assert_eq!(pack_mesh(&packed).unwrap(), packed);
        assert!(parse_mesh(&packed[..packed.len() - 3]).is_err());
    }

    #[test]
    fn levels_of_detail_follow_the_mesh_and_pack_with_it() {
        let quad = br#"{"positions":[0,0,0,1,0,0,1,1,0,0,1,0],"normals":[0,0,1,0,0,1,0,0,1,0,0,1],
            "uvs":[0,0,1,0,1,1,0,1],"indices":[0,1,2,0,2,3],"lods":[{"error":0.5,"indices":[0,1,2]}]}"#;
        let mesh = parse_mesh(quad).unwrap();
        assert_eq!(mesh.indices, [0, 1, 2, 0, 2, 3, 0, 1, 2]);
        assert_eq!(mesh.lods, [Lod { first: 0, count: 6, error: 0.0 }, Lod { first: 6, count: 3, error: 0.5 }]);
        assert_eq!(mesh.bounds.center, [0.5, 0.5, 0.0]);
        let packed = pack_mesh(quad).unwrap();
        assert_eq!(packed[5], MESH_SHORT_INDICES | MESH_LODS);
        let unpacked = parse_mesh(&packed).unwrap();
        assert_eq!((unpacked.indices, unpacked.lods), (mesh.indices, mesh.lods));
        assert_eq!(pack_mesh(&packed).unwrap(), packed);
        assert!(parse_mesh(&packed[..packed.len() - 2]).is_err());
        let mut longer = packed.clone();
        longer.extend([0, 0]);
        assert!(parse_mesh(&longer).is_err());
        // A level's indices must be triangles of the mesh's vertices, and
        // its error no smaller than the last's.
        let bad = |lods: &str| {
            let json = format!(
                r#"{{"positions":[0,0,0,1,0,0,1,1,0],"normals":[0,0,1,0,0,1,0,0,1],"uvs":[0,0,1,0,1,1],
                "indices":[0,1,2],"lods":{lods}}}"#
            );
            parse_mesh(json.as_bytes()).is_err()
        };
        assert!(bad(r#"[{"error":0.1,"indices":[0,1,3]}]"#));
        assert!(bad(r#"[{"error":0.1,"indices":[0,1]}]"#));
        assert!(bad(r#"[{"error":0.2,"indices":[0,1,2]},{"error":0.1,"indices":[0,1,2]}]"#));
        assert!(bad(r#"[{"error":-1,"indices":[0,1,2]}]"#));
        let four = r#"{"error":1,"indices":[0,1,2]}"#;
        assert!(bad(&format!("[{four},{four},{four},{four}]")));
        assert!(!bad(&format!("[{four},{four},{four}]")));
    }

    /// How long the game's meshes take to parse (docs/render-performance.md).
    #[test]
    #[ignore = "measures dist/gdev/assets; run with --ignored --nocapture in release"]
    fn mesh_parse_time() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../dist/gdev/assets");
        let mut files: Vec<_> = std::fs::read_dir(&root)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .filter(|path| path.to_string_lossy().ends_with(".mesh.json"))
            .collect();
        files.sort();
        let meshes: Vec<Vec<u8>> = files.iter().map(|path| std::fs::read(path).unwrap()).collect();
        let packed: Vec<Vec<u8>> = meshes.iter().map(|mesh| pack_mesh(mesh).unwrap()).collect();
        for (name, meshes) in [("JSON", &meshes), ("binary", &packed)] {
            let bytes: usize = meshes.iter().map(Vec::len).sum();
            let mut best = f64::INFINITY;
            for _ in 0..5 {
                let started = std::time::Instant::now();
                for mesh in meshes {
                    parse_mesh(mesh).unwrap();
                }
                best = best.min(started.elapsed().as_secs_f64());
            }
            eprintln!(
                "{} {name} meshes, {:.1} MB: parsed in {:.1} ms",
                meshes.len(),
                bytes as f64 / 1e6,
                best * 1000.0
            );
        }
    }
}
