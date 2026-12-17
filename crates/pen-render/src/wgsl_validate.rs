//! CPU-only Naga WGSL parse + semantic validation matrix across all `pen-render`
//! built-in shader variants (`MSAA 1/4` × `ForwardZ/ReversedZ` × `SDR/HDR` × blend modes),
//! standalone shaders, and OIT-derived shaders. Runs without a GPU adapter.

use crate::Display;
use crate::camera_precision::DepthMode;

fn validate(name: &str, wgsl: &str) {
    assert!(!wgsl.contains("${"), "{name} has unsubstituted template token");
    let module = naga::front::wgsl::parse_str(wgsl)
        .unwrap_or_else(|e| panic!("WGSL parse failed for {name}:\n{}", e.emit_to_string(wgsl)));
    let mut validator =
        naga::valid::Validator::new(naga::valid::ValidationFlags::all(), naga::valid::Capabilities::all());
    validator
        .validate(&module)
        .unwrap_or_else(|e| panic!("WGSL validation failed for {name}:\n{}", e.emit_to_string(wgsl)));
}

#[test]
fn naga_validates_all_builtin_shader_variants() {
    let depths = [DepthMode::ForwardZ, DepthMode::ReversedZ];
    let displays = [
        ("sdr", Display::SDR),
        (
            "hdr",
            Display {
                color_space: wgpu::SurfaceColorSpace::ExtendedSrgb,
                headroom: crate::display::DEFAULT_HEADROOM,
                white_nits: crate::display::REFERENCE_WHITE_NITS,
            },
        ),
    ];

    for samples in [1u32, 4u32] {
        validate(&format!("occlusion(msaa={samples})"), &crate::post::occlusion_shader(samples));
        validate(&format!("taa(msaa={samples})"), &crate::taa::shader(samples));
        validate(&format!("pbr_decal(msaa={samples})"), &crate::decals::pbr_shader(samples));
        for depth in depths {
            validate(
                &format!("atmosphere(msaa={samples}, {depth:?})"),
                &crate::post::atmosphere_shader(samples, depth),
            );
            validate(
                &format!("opaque_depth(msaa={samples}, {depth:?})"),
                &crate::post::opaque_depth_shader(samples, depth),
            );
            validate(&format!("ssgi(msaa={samples}, {depth:?})"), &crate::ssgi::shader(samples, depth));
            validate(&format!("dof(msaa={samples}, {depth:?})"), &crate::dof::shader(samples, depth));
            validate(&format!("motion_blur(msaa={samples}, {depth:?})"), &crate::motion_blur::shader(samples, depth));
            validate(&format!("subsurface(msaa={samples}, {depth:?})"), &crate::subsurface::shader(samples, depth));
            for paint in [false, true] {
                validate(
                    &format!("decal(msaa={samples}, paint={paint}, {depth:?})"),
                    &crate::decals::shader(samples, paint, depth),
                );
            }
        }
        for (tag, display) in &displays {
            validate(&format!("present(msaa={samples}, {tag})"), &crate::post::present_shader(samples, display));
        }
    }
    for (tag, display) in &displays {
        validate(&format!("tonemap({tag})"), &crate::post::tonemap_shader(display));
    }

    validate("backdrop", &crate::post::backdrop_shader());
    validate("bloom_down(first=true)", &crate::post::bloom_down_shader(true));
    validate("bloom_down(first=false)", &crate::post::bloom_down_shader(false));
    validate("bloom_up", &crate::post::bloom_up_shader());
    validate("volume_inject", &crate::volume::inject_shader());
    validate("volume_integrate", &crate::volume::integrate_shader());

    for additive in [false, true] {
        let add = if additive { "true" } else { "false" };
        let particles = include_str!("shaders/particle_quads.wgsl")
            .replace("${translucency}", crate::volume::TRANSLUCENCY_WGSL)
            .replace("${additive}", add);
        validate(&format!("particle_quads(additive={additive})"), &particles);

        let ribbons = include_str!("shaders/ribbons.wgsl")
            .replace("${translucency}", crate::volume::TRANSLUCENCY_WGSL)
            .replace("${additive}", add);
        validate(&format!("ribbons(additive={additive})"), &ribbons);
    }

    let toned = include_str!("shaders/toned.wgsl");
    validate("composite", &include_str!("shaders/composite.wgsl").replace("${tonedWgsl}", toned));
    validate("veil", &include_str!("shaders/veil.wgsl").replace("${tonedWgsl}", toned));
    validate(
        "decode",
        &include_str!("shaders/decode.wgsl").replace("${fullscreen}", include_str!("shaders/fullscreen.wgsl")),
    );
    validate(
        "meter",
        &include_str!("shaders/meter.wgsl").replace("${transfer}", include_str!("shaders/transfer.wgsl")),
    );
    for depth in depths {
        let (init_depth, far_op) = if depth == DepthMode::ReversedZ { ("1.0", "min") } else { ("0.0", "max") };
        validate(&format!("hiz({depth:?})"), &include_str!("shaders/hiz.wgsl").replace("${far_op}", far_op));
        for samples in [1u32, 4u32] {
            let depth_ty = if samples > 1 { "texture_depth_multisampled_2d" } else { "texture_depth_2d" };
            let src = include_str!("shaders/hiz_base.wgsl")
                .replace("${depth_texture}", depth_ty)
                .replace("${samples}", &samples.to_string())
                .replace("${init_depth}", init_depth)
                .replace("${far_op}", far_op);
            validate(&format!("hiz_base(msaa={samples}, {depth:?})"), &src);
        }
    }
}

#[test]
fn naga_validates_all_standalone_and_pbr_shaders() {
    let standalone: &[(&str, &str)] = &[
        ("adapt.wgsl", include_str!("shaders/adapt.wgsl")),
        ("atmosphere_lut.wgsl", include_str!("shaders/atmosphere_lut.wgsl")),
        ("clouds.wgsl", include_str!("shaders/clouds.wgsl")),
        ("cull.wgsl", include_str!("shaders/cull.wgsl")),
        ("environment_prefilter.wgsl", include_str!("shaders/environment_prefilter.wgsl")),
        ("environment_table.wgsl", include_str!("shaders/environment_table.wgsl")),
        ("foliage.wgsl", include_str!("shaders/foliage.wgsl")),
        ("gbuf_sync.wgsl", include_str!("shaders/gbuf_sync.wgsl")),
        ("gpu_particles_draw.wgsl", include_str!("shaders/gpu_particles_draw.wgsl")),
        ("gpu_particles_sim.wgsl", include_str!("shaders/gpu_particles_sim.wgsl")),
        ("hdri_ibl.wgsl", include_str!("shaders/hdri_ibl.wgsl")),
        ("jfa_outline.wgsl", include_str!("shaders/jfa_outline.wgsl")),
        ("lines.wgsl", include_str!("shaders/lines.wgsl")),
        ("meshlet_cull.wgsl", include_str!("shaders/meshlet_cull.wgsl")),
        ("meshlet_dag_cut.wgsl", include_str!("shaders/meshlet_dag_cut.wgsl")),
        ("mipmaps.wgsl", include_str!("shaders/mipmaps.wgsl")),
        ("morph.wgsl", include_str!("shaders/morph.wgsl")),
        ("msdf.wgsl", include_str!("shaders/msdf.wgsl")),
        ("oit_composite.wgsl", include_str!("shaders/oit_composite.wgsl")),
        ("opaque_mip.wgsl", include_str!("shaders/opaque_mip.wgsl")),
        ("particles.wgsl", include_str!("shaders/particles.wgsl")),
        ("post_fx.wgsl", include_str!("shaders/post_fx.wgsl")),
        ("probe_filter.wgsl", include_str!("shaders/probe_filter.wgsl")),
        ("render2d_rc2d.wgsl", include_str!("shaders/render2d_rc2d.wgsl")),
        ("render2d_sdf_ui.wgsl", include_str!("shaders/render2d_sdf_ui.wgsl")),
        ("render2d_sprites.wgsl", include_str!("shaders/render2d_sprites.wgsl")),
        ("render2d_tilemap.wgsl", include_str!("shaders/render2d_tilemap.wgsl")),
        ("rt_combined.wgsl", include_str!("shaders/rt_combined.wgsl")),
        ("sharc.wgsl", include_str!("shaders/sharc.wgsl")),
        ("svgf.wgsl", include_str!("shaders/svgf.wgsl")),
        ("svgf_prep.wgsl", include_str!("shaders/svgf_prep.wgsl")),
        ("terrain.wgsl", include_str!("shaders/terrain.wgsl")),
        ("thin_gbuffer.wgsl", include_str!("shaders/thin_gbuffer.wgsl")),
        ("upscale_rcas.wgsl", include_str!("shaders/upscale_rcas.wgsl")),
        ("velocity.wgsl", include_str!("shaders/velocity.wgsl")),
        ("water.wgsl", include_str!("shaders/water.wgsl")),
        ("yuv420_to_rgba.wgsl", include_str!("shaders/yuv420_to_rgba.wgsl")),
    ];
    for &(name, src) in standalone {
        validate(name, src);
    }

    // Validate probe_finalise composed with environment.wgsl.
    let probe_finalise =
        format!("{}\n{}", include_str!("shaders/environment.wgsl"), include_str!("shaders/probe_finalise.wgsl"));
    validate("probe_finalise", &probe_finalise);

    // Validate composed TLAS RT + DDGI + ReSTIR + Lightmap shaders (which embed traversal/SHaRC helpers).
    let sw_tlas_decl = "@group(0) @binding(1) var<storage, read> tlas_nodes: array<BvhNode>;";
    let traversal = crate::ray_tracing::TLAS_TRAVERSAL_WGSL;
    let sharc_hash = crate::sharc::SHARC_HASH_WGSL;
    let sharc_ro = crate::sharc::SHARC_QUERY_RO_FN_WGSL;

    let tlas_body = crate::ray_tracing::TLAS_RAYTRACE_WGSL.replace("// __TLAS_BINDING_1__", sw_tlas_decl);
    validate("tlas_raytrace(sw)", &format!("{traversal}\n{sharc_hash}\n{sharc_ro}\n{tlas_body}"));

    let ddgi_body = include_str!("shaders/ddgi.wgsl").replace("// __TLAS_BINDING_1__", sw_tlas_decl);
    validate("ddgi(sw)", &format!("{traversal}\n{ddgi_body}"));

    let restir_body = include_str!("shaders/restir.wgsl").replace("// __TLAS_BINDING_1__", sw_tlas_decl);
    validate("restir(sw)", &format!("{traversal}\n{restir_body}"));

    let restir_spec_body = format!(
        "{traversal}\n{restir_body}\n{sharc_hash}\n{sharc_ro}\n{}",
        include_str!("shaders/restir_specular.wgsl")
    );
    validate("restir_specular(sw)", &restir_spec_body);

    let restir_sharc_body =
        format!("{}\n{}", crate::sharc::SHARC_COMMON_WGSL, include_str!("shaders/restir_sharc.wgsl"));
    validate("restir_sharc", &restir_sharc_body);

    let lightmap_body = format!(
        "{traversal}\n{}",
        include_str!("shaders/lightmap_bake.wgsl").replace("// __TLAS_BINDING_1__", sw_tlas_decl)
    );
    validate("lightmap_bake(sw)", &lightmap_body);

    // Validate expanded standard_pbr.wgsl (via #include "pen/lighting.wgsl") and its OIT derivative.
    let standard_pbr =
        crate::preprocess_wgsl("standard_pbr.wgsl", include_str!("shaders/standard_pbr.wgsl"), &mut |k| {
            anyhow::bail!("unexpected local include {k}")
        })
        .expect("standard_pbr.wgsl must preprocess");
    validate("standard_pbr.wgsl", &standard_pbr);
    let oit_pbr = crate::oit::derive_oit_wgsl(&standard_pbr, wgpu::Backend::BrowserWebGpu)
        .expect("standard_pbr.wgsl must derive OIT");
    validate("standard_pbr.wgsl(oit)", &oit_pbr);
}
