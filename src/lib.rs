mod hit_shading;
mod query;
mod skinning;
mod texture;

use godot::classes::{
    ArrayMesh, BaseMaterial3D, Material, Mesh, MeshInstance3D, Skeleton3D, Skin, Texture2D,
    base_material_3d::{
        BillboardMode, BlendMode, DistanceFadeMode, Feature, Flags, ShadingMode, TextureParam,
        Transparency,
    },
    mesh::{ArrayType, PrimitiveType},
};
use godot::prelude::*;
use std::{cell::Cell, collections::HashMap, rc::Rc};

const REFLECTION_COLOR_META: &str = "rt_reflection_color";
const TRANSMISSION_COLOR_META: &str = "rt_transmission_color";
const SURFACE_MATERIAL_META: &str = "rt_surface_material";
const SURFACE_MATERIALS_META: &str = "rt_surface_materials";
const REFLECTION_ONLY_META: &str = "rt_reflection_only";
const SKIN_META: &str = "rt_skin";
const SKELETON_META: &str = "rt_skeleton";

const PART_WHOLE_MESH: u64 = 0;
const PART_TRANSMISSIVE_SURFACE_TAG: u64 = 1_u64 << 63;
const PART_OPAQUE_GROUP_TAG: u64 = 1_u64 << 62;
const PART_METALLIC_SURFACE_TAG: u64 = 1_u64 << 61;
const PART_SKINNED_NODE_TAG: u64 = 1_u64 << 60;

const DIELECTRIC_F0: f32 = 0.04;
const DIELECTRIC_SURFACE: [f32; 4] = [DIELECTRIC_F0, DIELECTRIC_F0, DIELECTRIC_F0, 0.0];
const METALLIC_EPS: f32 = 0.01;
const MAX_SKINNED_REST_CACHE: usize = 64;

pub(crate) type BlasKey = (i64, u64);

#[derive(Clone)]
pub(crate) struct Instance {
    pub blas_key: BlasKey,
    pub transform: Transform3D,
    pub faces: PackedVector3Array,
    pub transmissive: bool,
    pub dynamic: bool,
    pub reflection_only: bool,
}

struct HardwareRt;
#[gdextension]
unsafe impl ExtensionLibrary for HardwareRt {}

fn filter_finite_triangles(faces: PackedVector3Array) -> PackedVector3Array {
    if faces.as_slice().iter().any(|p| !p.is_finite()) {
        faces
            .as_slice()
            .chunks_exact(3)
            .filter(|tri| tri.iter().all(|p| p.is_finite()))
            .flatten()
            .copied()
            .collect()
    } else {
        faces
    }
}

fn extract_surface_triangles(mesh: &Gd<Mesh>, surface: i32) -> PackedVector3Array {
    let primitive = mesh
        .clone()
        .try_cast::<ArrayMesh>()
        .map(|array_mesh| array_mesh.surface_get_primitive_type(surface))
        .unwrap_or(PrimitiveType::TRIANGLES);
    if primitive != PrimitiveType::TRIANGLES && primitive != PrimitiveType::TRIANGLE_STRIP {
        return PackedVector3Array::new();
    }
    let arrays = mesh.surface_get_arrays(surface);
    let vertex_slot = ArrayType::VERTEX.ord() as usize;
    if arrays.len() <= vertex_slot {
        return PackedVector3Array::new();
    }
    let Ok(vertices) = arrays.at(vertex_slot).try_to::<PackedVector3Array>() else {
        return PackedVector3Array::new();
    };
    let verts = vertices.as_slice();
    if verts.len() < 3 {
        return PackedVector3Array::new();
    }
    let index_slot = ArrayType::INDEX.ord() as usize;
    let indices = if arrays.len() > index_slot {
        arrays
            .at(index_slot)
            .try_to::<PackedInt32Array>()
            .ok()
            .filter(|arr| !arr.is_empty())
    } else {
        None
    };

    let mut out = Vec::new();
    let push_tri = |out: &mut Vec<Vector3>, a: Vector3, b: Vector3, c: Vector3| {
        if a.is_finite() && b.is_finite() && c.is_finite() {
            out.push(a);
            out.push(b);
            out.push(c);
        }
    };

    if let Some(indices) = indices {
        let idx = indices.as_slice();
        if primitive == PrimitiveType::TRIANGLES {
            out.reserve(idx.len());
            for tri in idx.chunks_exact(3) {
                let (i0, i1, i2) = (tri[0] as usize, tri[1] as usize, tri[2] as usize);
                if i0 < verts.len() && i1 < verts.len() && i2 < verts.len() {
                    push_tri(&mut out, verts[i0], verts[i1], verts[i2]);
                }
            }
        } else {
            out.reserve(idx.len().saturating_sub(2) * 3);
            for i in 0..idx.len().saturating_sub(2) {
                let (a, b, c) = if i % 2 == 0 {
                    (idx[i] as usize, idx[i + 1] as usize, idx[i + 2] as usize)
                } else {
                    (idx[i + 1] as usize, idx[i] as usize, idx[i + 2] as usize)
                };
                if a < verts.len() && b < verts.len() && c < verts.len() {
                    push_tri(&mut out, verts[a], verts[b], verts[c]);
                }
            }
        }
    } else if primitive == PrimitiveType::TRIANGLES {
        out.reserve(verts.len());
        for tri in verts.chunks_exact(3) {
            push_tri(&mut out, tri[0], tri[1], tri[2]);
        }
    } else {
        out.reserve(verts.len().saturating_sub(2) * 3);
        for i in 0..verts.len().saturating_sub(2) {
            if i % 2 == 0 {
                push_tri(&mut out, verts[i], verts[i + 1], verts[i + 2]);
            } else {
                push_tri(&mut out, verts[i + 1], verts[i], verts[i + 2]);
            }
        }
    }

    PackedVector3Array::from(out.as_slice())
}

// Mesh resources may be shared by many nodes. Only re-extract triangles after
// Resource.changed, and disconnect the listener when the last instance leaves.
struct Snapshot {
    mesh: Gd<Mesh>,
    dirty: Rc<Cell<bool>>,
    callback: Callable,
    faces: PackedVector3Array,
    faces_loaded: bool,
    surface_faces: HashMap<i32, PackedVector3Array>,
    static_hit: Option<hit_shading::StaticHitMeshData>,
    revision: u64,
    seen: bool,
}

impl Snapshot {
    fn new(mesh: Gd<Mesh>) -> Self {
        let dirty = Rc::new(Cell::new(true));
        let flag = dirty.clone();
        let callback = Callable::from_fn("invalidate_rt_mesh", move |_| flag.set(true));
        Signal::from_object_signal(&mesh, "changed").connect(&callback);
        Self {
            mesh,
            dirty,
            callback,
            faces: Default::default(),
            faces_loaded: false,
            surface_faces: HashMap::new(),
            static_hit: None,
            revision: 0,
            seen: false,
        }
    }

    fn sync_dirty(&mut self) {
        self.seen = true;
        if self.dirty.replace(false) {
            self.faces = PackedVector3Array::new();
            self.faces_loaded = false;
            self.surface_faces.clear();
            self.static_hit = None;
            self.revision = self.revision.wrapping_add(1);
        }
    }

    fn read(&mut self) -> PackedVector3Array {
        self.sync_dirty();
        if !self.faces_loaded {
            self.faces = filter_finite_triangles(self.mesh.get_faces());
            self.faces_loaded = true;
        }
        self.faces.clone()
    }

    fn read_surface(&mut self, surface: i32) -> PackedVector3Array {
        self.sync_dirty();
        self.surface_faces
            .entry(surface)
            .or_insert_with(|| extract_surface_triangles(&self.mesh, surface))
            .clone()
    }

    fn read_static_hit(&mut self) -> (&hit_shading::StaticHitMeshData, u64) {
        self.sync_dirty();
        if self.static_hit.is_none() {
            self.static_hit = Some(hit_shading::StaticHitMeshData::extract(&self.mesh));
        }
        (
            self.static_hit.as_ref().expect("static hit data populated"),
            self.revision,
        )
    }
}

impl Drop for Snapshot {
    fn drop(&mut self) {
        let signal = Signal::from_object_signal(&self.mesh, "changed");
        if signal.is_connected(&self.callback) {
            signal.disconnect(&self.callback);
        }
    }
}

// Bounded LRU cache for extracted skinned rest-pose geometry (vertices, weights,
// indices, blend deltas). Survives character crowd churn without repeating GPU
// surface_get_arrays readbacks, does not keep freed Meshes alive (stores InstanceId),
// and invalidates immediately on Resource.changed.
struct SkinnedSnapshot {
    mesh_id: InstanceId,
    dirty: Rc<Cell<bool>>,
    callback: Callable,
    data: Option<skinning::SkinnedMeshData>,
    revision: u64,
    last_used: u64,
}

impl SkinnedSnapshot {
    fn new(mesh: &Gd<Mesh>, tick: u64) -> Self {
        let mesh_id = mesh.instance_id();
        let dirty = Rc::new(Cell::new(true));
        let flag = dirty.clone();
        let callback = Callable::from_fn("invalidate_rt_skinned_mesh", move |_| flag.set(true));
        Signal::from_object_signal(mesh, "changed").connect(&callback);
        Self {
            mesh_id,
            dirty,
            callback,
            data: None,
            revision: 0,
            last_used: tick,
        }
    }

    fn read(&mut self, mesh: &Gd<Mesh>, tick: u64) -> (&skinning::SkinnedMeshData, u64, bool) {
        self.last_used = tick;
        let extracted = if self.dirty.replace(false) || self.data.is_none() {
            self.data = Some(skinning::SkinnedMeshData::extract(mesh));
            self.revision = self.revision.wrapping_add(1);
            true
        } else {
            false
        };
        (self.data.as_ref().expect("skinned data populated"), self.revision, extracted)
    }

    fn is_alive(&self) -> bool {
        Gd::<Mesh>::try_from_instance_id(self.mesh_id).is_ok()
    }
}

impl Drop for SkinnedSnapshot {
    fn drop(&mut self) {
        if let Ok(mesh) = Gd::<Mesh>::try_from_instance_id(self.mesh_id) {
            let signal = Signal::from_object_signal(&mesh, "changed");
            if signal.is_connected(&self.callback) {
                signal.disconnect(&self.callback);
            }
        }
    }
}

fn finite_nonneg_rgb(color: Color) -> Option<[f32; 3]> {
    if color.r.is_finite() && color.g.is_finite() && color.b.is_finite() {
        Some([color.r.max(0.0), color.g.max(0.0), color.b.max(0.0)])
    } else {
        None
    }
}

fn srgb_to_linear_rgb(color: Color) -> Option<[f32; 3]> {
    let [r, g, b] = finite_nonneg_rgb(color)?;
    finite_nonneg_rgb(Color::from_rgb(r, g, b).srgb_to_linear())
}

fn is_opaque_base_material(material: &BaseMaterial3D) -> bool {
    material.get_transparency() == Transparency::DISABLED
        && material.get_blend_mode() == BlendMode::MIX
        && !material.get_feature(Feature::REFRACTION)
        && !material.get_flag(Flags::USE_SHADOW_TO_OPACITY)
        && !material.is_proximity_fade_enabled()
        && material.get_distance_fade() != DistanceFadeMode::PIXEL_ALPHA
}

// Dielectric glass/water BaseMaterial3D classification. Excludes alpha cutouts
// (scissor/hash), additive/multiplicative/unshaded FX, billboards, fades, and metals.
fn is_transmissive_base_material(material: &BaseMaterial3D) -> bool {
    if material.get_blend_mode() != BlendMode::MIX
        || material.get_shading_mode() == ShadingMode::UNSHADED
        || material.get_billboard_mode() != BillboardMode::DISABLED
        || material.get_flag(Flags::USE_SHADOW_TO_OPACITY)
        || material.is_proximity_fade_enabled()
        || material.get_distance_fade() == DistanceFadeMode::PIXEL_ALPHA
        || material.get_metallic() >= 0.5
    {
        return false;
    }
    let transparency = material.get_transparency();
    let refraction = material.get_feature(Feature::REFRACTION);
    if refraction
        && matches!(
            transparency,
            Transparency::DISABLED | Transparency::ALPHA | Transparency::ALPHA_DEPTH_PRE_PASS
        )
    {
        return true;
    }
    if matches!(
        transparency,
        Transparency::ALPHA | Transparency::ALPHA_DEPTH_PRE_PASS
    ) {
        let alpha = material.get_albedo().a;
        return alpha.is_finite()
            && alpha > 0.01
            && alpha < 0.99
            && material.get_roughness() <= 0.6;
    }
    false
}

fn transmission_from_material(material: &Gd<Material>) -> Option<[f32; 3]> {
    let Ok(base) = material.clone().try_cast::<BaseMaterial3D>() else {
        return None;
    };
    if !is_transmissive_base_material(&base) {
        return None;
    }
    let albedo = base.get_albedo();
    let alpha = if albedo.a.is_finite() {
        albedo.a.clamp(0.0, 1.0)
    } else {
        1.0
    };
    let base_t = if base.get_feature(Feature::REFRACTION) && alpha >= 0.99 {
        0.85
    } else {
        (1.0 - alpha).clamp(0.0, 1.0)
    };
    if base_t <= 0.01 {
        return None;
    }
    let [ar, ag, ab] = srgb_to_linear_rgb(albedo)?;
    // Beer-Lambert-inspired single-pass tint: clearer glass stays closer to neutral,
    // higher opacity tints transmitted light more strongly toward linear albedo.
    let tint_weight = (0.5 + 0.5 * alpha).clamp(0.5, 0.95);
    let tint = |c: f32| (1.0 - tint_weight) + tint_weight * c.clamp(0.0, 1.0);
    let rgb = [
        (base_t * tint(ar)).clamp(0.0, 1.0),
        (base_t * tint(ag)).clamp(0.0, 1.0),
        (base_t * tint(ab)).clamp(0.0, 1.0),
    ];
    if rgb[0].max(rgb[1]).max(rgb[2]) > 0.01 {
        Some(rgb)
    } else {
        None
    }
}

fn meta_transmission_override(
    instance: &MeshInstance3D,
    meta_key: &StringName,
) -> Option<Option<[f32; 3]>> {
    if !instance.has_meta(meta_key) {
        return None;
    }
    if let Ok(color) = instance.get_meta(meta_key).try_to::<Color>() {
        if let Some([r, g, b]) = finite_nonneg_rgb(color) {
            let rgb = [r.min(1.0), g.min(1.0), b.min(1.0)];
            if rgb[0].max(rgb[1]).max(rgb[2]) > 0.01 {
                return Some(Some(rgb));
            }
            return Some(None);
        }
    }
    Some(None)
}

fn surface_from_color(color: Color) -> [f32; 4] {
    if color.r.is_finite() && color.g.is_finite() && color.b.is_finite() && color.a.is_finite() {
        let m = color.a.clamp(0.0, 1.0);
        if m > METALLIC_EPS {
            return [
                color.r.clamp(0.0, 1.0),
                color.g.clamp(0.0, 1.0),
                color.b.clamp(0.0, 1.0),
                m,
            ];
        }
    }
    DIELECTRIC_SURFACE
}

fn meta_surface_override(instance: &MeshInstance3D, meta_key: &StringName) -> Option<[f32; 4]> {
    if !instance.has_meta(meta_key) {
        return None;
    }
    if let Ok(color) = instance.get_meta(meta_key).try_to::<Color>() {
        return Some(surface_from_color(color));
    }
    None
}

fn meta_surface_map(
    instance: &MeshInstance3D,
    meta_key: &StringName,
) -> Option<HashMap<i32, [f32; 4]>> {
    if !instance.has_meta(meta_key) {
        return None;
    }
    let Ok(dict) = instance.get_meta(meta_key).try_to::<VarDictionary>() else {
        return None;
    };
    if dict.is_empty() {
        return None;
    }
    let mut out = HashMap::new();
    for (k, v) in dict.iter_shared() {
        if let (Ok(idx), Ok(color)) = (k.try_to::<i64>(), v.try_to::<Color>()) {
            out.insert(idx as i32, surface_from_color(color));
        }
    }
    if out.is_empty() { None } else { Some(out) }
}

fn surface_from_material(
    material: &Gd<Material>,
    textures: &mut texture::TextureCache,
) -> [f32; 4] {
    let Ok(base) = material.clone().try_cast::<BaseMaterial3D>() else {
        return DIELECTRIC_SURFACE;
    };
    if !is_opaque_base_material(&base) {
        return DIELECTRIC_SURFACE;
    }
    let metallic = base.get_metallic();
    if !metallic.is_finite() || metallic <= METALLIC_EPS {
        return DIELECTRIC_SURFACE;
    }
    let Some(albedo_lin) = srgb_to_linear_rgb(base.get_albedo()) else {
        return DIELECTRIC_SURFACE;
    };
    let albedo_tex = base.get_texture(TextureParam::ALBEDO);
    let metallic_tex = base.get_texture(TextureParam::METALLIC);
    let roughness_tex = base.get_texture(TextureParam::ROUGHNESS);
    let roughness = base.get_roughness();
    let roughness_scalar = if roughness.is_finite() {
        roughness.clamp(0.0, 1.0)
    } else {
        1.0
    };
    let (f0, eff_metallic) = textures.metallic_surface_params(
        albedo_lin,
        albedo_tex.as_ref(),
        metallic,
        metallic_tex.as_ref(),
        base.get_metallic_texture_channel(),
        roughness_scalar,
        roughness_tex.as_ref(),
        base.get_roughness_texture_channel(),
    );
    if eff_metallic <= METALLIC_EPS {
        return DIELECTRIC_SURFACE;
    }
    [f0[0], f0[1], f0[2], eff_metallic]
}

fn reflection_from_material(
    material: &Gd<Material>,
    ambient: f32,
    textures: &mut texture::TextureCache,
) -> [f32; 4] {
    let Ok(base) = material.clone().try_cast::<BaseMaterial3D>() else {
        return [0.0; 4];
    };
    if !is_opaque_base_material(&base) && !is_transmissive_base_material(&base) {
        return [0.0; 4];
    }
    let Some([mut ar, mut ag, mut ab]) = srgb_to_linear_rgb(base.get_albedo()) else {
        return [0.0; 4];
    };
    if let Some(alb_tex) = base.get_texture(TextureParam::ALBEDO) {
        if let Some([tr, tg, tb]) = textures.mean_linear_rgb(&alb_tex) {
            ar *= tr;
            ag *= tg;
            ab *= tb;
        }
    }
    let albedo_scale = if base.get_shading_mode() == ShadingMode::UNSHADED {
        1.0
    } else {
        ambient
    };
    let mut r = ar * albedo_scale;
    let mut g = ag * albedo_scale;
    let mut b = ab * albedo_scale;
    if base.get_feature(Feature::EMISSION) {
        let energy = base.get_emission_energy_multiplier();
        if !energy.is_finite() {
            return [0.0; 4];
        }
        let energy = energy.max(0.0);
        if energy > 0.0 {
            let Some([mut er, mut eg, mut eb]) = srgb_to_linear_rgb(base.get_emission()) else {
                return [0.0; 4];
            };
            if let Some(emi_tex) = base.get_texture(TextureParam::EMISSION) {
                if let Some([tr, tg, tb]) = textures.mean_linear_rgb(&emi_tex) {
                    er *= tr;
                    eg *= tg;
                    eb *= tb;
                }
            }
            r += er * energy;
            g += eg * energy;
            b += eb * energy;
        }
    }
    if r.is_finite() && g.is_finite() && b.is_finite() {
        [r, g, b, 1.0]
    } else {
        [0.0; 4]
    }
}

fn reflection_meta_color(instance: &MeshInstance3D, meta_key: &StringName) -> Option<[f32; 4]> {
    if !instance.has_meta(meta_key) {
        return None;
    }
    if let Ok(color) = instance.get_meta(meta_key).try_to::<Color>() {
        return Some(match finite_nonneg_rgb(color) {
            Some([r, g, b]) => [r, g, b, 1.0],
            None => [0.0; 4],
        });
    }
    None
}

// Main thread only. Evaluates a single linear fallback radiance + validity flag
// for an accepted MeshInstance3D without retaining any scene objects.
fn reflection_material(
    instance: &MeshInstance3D,
    mesh: &Mesh,
    meta_key: &StringName,
    ambient: f32,
    textures: &mut texture::TextureCache,
) -> [f32; 4] {
    if let Some(color) = reflection_meta_color(instance, meta_key) {
        return color;
    }
    let material = if let Some(override_mat) = instance.get_material_override() {
        override_mat
    } else if mesh.get_surface_count() == 1 {
        let Some(active) = instance.get_active_material(0) else {
            return [0.0; 4];
        };
        active
    } else {
        return [0.0; 4];
    };
    reflection_from_material(&material, ambient, textures)
}

fn reflection_only_meta(instance: &MeshInstance3D, meta_key: &StringName, default: bool) -> bool {
    if !instance.has_meta(meta_key) {
        return default;
    }
    instance
        .get_meta(meta_key)
        .try_to::<bool>()
        .unwrap_or(default)
}

fn resolve_skin_and_skeleton(
    instance: &MeshInstance3D,
    skin_meta: &StringName,
    skeleton_meta: &StringName,
) -> Option<Option<(Gd<Skin>, Gd<Skeleton3D>)>> {
    // Check either native MeshInstance3D.skin or proxy rt_skin metadata.
    let skin = if let Some(native) = instance.get_skin() {
        Some(native)
    } else if instance.has_meta(skin_meta) {
        instance.get_meta(skin_meta).try_to::<Gd<Skin>>().ok()
    } else {
        None
    };
    let skin = skin?;

    // Resolve skeleton from proxy rt_skeleton metadata or native skeleton_path.
    let skeleton = if instance.has_meta(skeleton_meta) {
        instance
            .get_meta(skeleton_meta)
            .try_to::<Gd<Skeleton3D>>()
            .ok()
    } else {
        let skel_path = instance.get_skeleton_path();
        if skel_path.is_empty() {
            None
        } else {
            instance
                .get_node_or_null(&skel_path)
                .and_then(|n| n.try_cast::<Skeleton3D>().ok())
        }
    };
    // Return Some(None) when skinned but skeleton is invalid/missing so caller skips
    // rather than falling back to static rest-pose triangles (prevents rest-pose ghosts).
    Some(skeleton.map(|skel| (skin, skel)))
}

fn hash_surface_group(surfaces: &[i32]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &s in surfaces {
        hash ^= s as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    // Keep tag bits distinct from PART_WHOLE_MESH, PART_TRANSMISSIVE_SURFACE_TAG,
    // PART_METALLIC_SURFACE_TAG, and PART_SKINNED_NODE_TAG.
    PART_OPAQUE_GROUP_TAG | (hash & ((1_u64 << 60) - 1))
}

/// Immutable geometry handoff. No live scene nodes cross the thread boundary.
#[derive(GodotClass)]
#[class(base=RefCounted, no_init)]
struct RtFrame {
    base: Base<RefCounted>,
    instances: Vec<Instance>,
    reflection_materials: PackedFloat32Array,
    transmission_materials: PackedFloat32Array,
    has_transmissive: bool,
    surface_materials: PackedFloat32Array,
    has_metallic: bool,
    has_hit_attributes: bool,
    hit_instances: PackedByteArray,
    hit_indices: PackedByteArray,
    hit_vertices: PackedByteArray,
    hit_topology_version: i64,
    hit_vertices_version: i64,
}

#[godot_api]
impl RtFrame {
    #[func]
    fn reflection_materials(&self) -> PackedFloat32Array {
        self.reflection_materials.clone()
    }

    #[func]
    fn transmission_materials(&self) -> PackedFloat32Array {
        self.transmission_materials.clone()
    }

    #[func]
    fn has_transmissive(&self) -> bool {
        self.has_transmissive
    }

    #[func]
    fn surface_materials(&self) -> PackedFloat32Array {
        self.surface_materials.clone()
    }

    #[func]
    fn has_metallic(&self) -> bool {
        self.has_metallic
    }

    #[func]
    fn has_hit_attributes(&self) -> bool {
        self.has_hit_attributes
    }

    #[func]
    fn hit_instances(&self) -> PackedByteArray {
        self.hit_instances.clone()
    }

    #[func]
    fn hit_indices(&self) -> PackedByteArray {
        self.hit_indices.clone()
    }

    #[func]
    fn hit_vertices(&self) -> PackedByteArray {
        self.hit_vertices.clone()
    }

    #[func]
    fn hit_topology_version(&self) -> i64 {
        self.hit_topology_version
    }

    #[func]
    fn hit_vertices_version(&self) -> i64 {
        self.hit_vertices_version
    }
}

/// Construct, update and release exclusively on the rendering thread.
#[derive(GodotClass)]
#[class(base=RefCounted, init)]
struct RtRenderScene {
    base: Base<RefCounted>,
    cache: query::Cache,
}

#[godot_api]
impl RtRenderScene {
    #[func]
    fn update_scene(&mut self, rd: Gd<godot::classes::RenderingDevice>, frame: Gd<RtFrame>) -> Rid {
        match self.cache.render_scene(rd, &frame.bind().instances) {
            Ok(tlas) => tlas,
            Err(message) => {
                godot_warn!("{message}");
                Rid::Invalid
            }
        }
    }
}

/// Main-thread capture session. Use one per independently traced scene.
#[derive(GodotClass)]
#[class(base=RefCounted, init)]
struct RtGeometry {
    base: Base<RefCounted>,
    meshes: HashMap<i64, Snapshot>,
    skinned_meshes: HashMap<i64, SkinnedSnapshot>,
    skinned_tick: u64,
    skinned_rest_extractions: i64,
    skinned_rest_cache_hits: i64,
    skinning: skinning::SkinningState,
    hit_materials: hit_shading::HitMaterialCache,
    textures: texture::TextureCache,
    cache: query::Cache,
}

impl RtGeometry {
    fn evict_skinned_rest_if_full(&mut self) {
        if self.skinned_meshes.len() < MAX_SKINNED_REST_CACHE {
            return;
        }
        self.skinned_meshes.retain(|_, entry| entry.is_alive());
        if self.skinned_meshes.len() >= MAX_SKINNED_REST_CACHE {
            if let Some(oldest_key) = self
                .skinned_meshes
                .iter()
                .min_by_key(|(_, entry)| entry.last_used)
                .map(|(k, _)| *k)
            {
                self.skinned_meshes.remove(&oldest_key);
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn collect_instances(
        &mut self,
        root: Gd<Node>,
        mut reflection_materials: Option<&mut Vec<f32>>,
        mut transmission_materials: Option<&mut Vec<f32>>,
        mut surface_materials: Option<&mut Vec<f32>>,
        mut hit_builder: Option<&mut hit_shading::HitBufferBuilder>,
        ambient: f32,
    ) -> (Vec<Instance>, bool, bool) {
        self.textures.begin_frame();
        let refl_meta_key = reflection_materials
            .as_ref()
            .map(|_| StringName::from(REFLECTION_COLOR_META));
        let trans_meta_key = StringName::from(TRANSMISSION_COLOR_META);
        let surf_meta_key = StringName::from(SURFACE_MATERIAL_META);
        let surf_map_key = StringName::from(SURFACE_MATERIALS_META);
        let refl_only_key = StringName::from(REFLECTION_ONLY_META);
        let hit_mats_key = StringName::from(hit_shading::HIT_MATERIALS_META);
        let skin_meta_key = StringName::from(SKIN_META);
        let skel_meta_key = StringName::from(SKELETON_META);

        let mut instances = Vec::new();
        let mut has_transmissive = false;
        let mut has_metallic = false;
        let mut bone_pose_cache: HashMap<(i64, i32), Transform3D> = HashMap::new();
        let mut pending = vec![root];

        while let Some(node) = pending.pop() {
            pending.extend(node.get_children().iter_shared());
            let Ok(instance) = node.try_cast::<MeshInstance3D>() else {
                continue;
            };
            if !instance.is_visible_in_tree() {
                continue;
            }
            let Some(mesh) = instance.get_mesh() else {
                continue;
            };
            let world = instance.get_global_transform();
            if !world.is_finite() || world.basis.determinant() == 0.0 {
                continue;
            }
            let mesh_id = mesh.instance_id().to_i64();
            let node_id = instance.instance_id().to_i64();

            // Live skinned mesh path (animated characters / armor / hair).
            // Never fall back to unskinned rest-pose geometry if the skeleton is invalid.
            if let Some(skin_pair) =
                resolve_skin_and_skeleton(&instance, &skin_meta_key, &skel_meta_key)
            {
                let Some((skin, skeleton)) = skin_pair else {
                    continue;
                };
                self.skinned_tick = self.skinned_tick.wrapping_add(1);
                let tick = self.skinned_tick;
                if !self.skinned_meshes.contains_key(&mesh_id) {
                    self.evict_skinned_rest_if_full();
                    self.skinned_meshes
                        .insert(mesh_id, SkinnedSnapshot::new(&mesh, tick));
                }
                let entry = self
                    .skinned_meshes
                    .get_mut(&mesh_id)
                    .expect("skinned snapshot inserted");
                let (skinned_data, mesh_revision, extracted) = entry.read(&mesh, tick);
                if extracted {
                    self.skinned_rest_extractions += 1;
                } else {
                    self.skinned_rest_cache_hits += 1;
                }
                let Some(posed) = self.skinning.pose_mesh(
                    &instance,
                    mesh_id,
                    mesh_revision,
                    skinned_data,
                    &skin,
                    &skeleton,
                    &mut bone_pose_cache,
                ) else {
                    continue;
                };

                let reflection_only = reflection_only_meta(&instance, &refl_only_key, true);
                let explicit_refl = refl_meta_key
                    .as_ref()
                    .and_then(|key| reflection_meta_color(&instance, key));

                // Compute offscreen fallback color (supports multi-surface character meshes
                // via triangle-weighted average when no single override/meta is given).
                if let Some(materials) = reflection_materials.as_deref_mut() {
                    let color = if let Some(c) = explicit_refl {
                        c
                    } else if let Some(ov) = instance.get_material_override() {
                        reflection_from_material(&ov, ambient, &mut self.textures)
                    } else {
                        let mut acc = [0.0_f64; 3];
                        let mut weight_sum = 0.0_f64;
                        for surf in &skinned_data.surfaces {
                            let tris = surf.triangle_count() as f64;
                            if tris <= 0.0 {
                                continue;
                            }
                            if let Some(mat) = instance.get_active_material(surf.surface_index) {
                                let c = reflection_from_material(&mat, ambient, &mut self.textures);
                                if c[3] > 0.0 {
                                    acc[0] += c[0] as f64 * tris;
                                    acc[1] += c[1] as f64 * tris;
                                    acc[2] += c[2] as f64 * tris;
                                    weight_sum += tris;
                                }
                            }
                        }
                        if weight_sum > 0.0 {
                            [
                                (acc[0] / weight_sum) as f32,
                                (acc[1] / weight_sum) as f32,
                                (acc[2] / weight_sum) as f32,
                                1.0,
                            ]
                        } else {
                            [0.0; 4]
                        }
                    };
                    materials.extend_from_slice(&color);
                }

                // Per-hit shaded vertex attributes (skin, hair, dyed armor, brass trim, posed normals)
                // unless caller supplied an explicit flat rt_reflection_color override.
                if let Some(hb) = hit_builder.as_deref_mut() {
                    if explicit_refl.is_none() {
                        if let Some((static_verts, flags, mat_sig)) = self.hit_materials.bake_skinned(
                            &instance,
                            mesh_id,
                            mesh_revision,
                            skinned_data,
                            &hit_mats_key,
                            &mut self.textures,
                        ) {
                            hb.push_mesh(
                                mesh_id,
                                mesh_revision,
                                mat_sig,
                                posed.pose_hash,
                                flags,
                                &skinned_data.flat_tri_indices,
                                static_verts,
                                &posed.packed_normals,
                            );
                        } else {
                            hb.push_none();
                        }
                    } else {
                        hb.push_none();
                    }
                }

                if let Some(trans_out) = transmission_materials.as_deref_mut() {
                    trans_out.extend_from_slice(&[0.0; 4]);
                }

                if let Some(surf_out) = surface_materials.as_deref_mut() {
                    let surf_val = if let Some(meta_s) =
                        meta_surface_override(&instance, &surf_meta_key)
                    {
                        meta_s
                    } else if let Some(ov) = instance.get_material_override() {
                        surface_from_material(&ov, &mut self.textures)
                    } else {
                        let mut f0_acc = [0.0_f64; 3];
                        let mut m_acc = 0.0_f64;
                        let mut m_weight = 0.0_f64;
                        let mut total_w = 0.0_f64;
                        for surf in &skinned_data.surfaces {
                            let tris = surf.triangle_count() as f64;
                            if tris <= 0.0 {
                                continue;
                            }
                            let s_val = instance
                                .get_active_material(surf.surface_index)
                                .map(|m| surface_from_material(&m, &mut self.textures))
                                .unwrap_or(DIELECTRIC_SURFACE);
                            total_w += tris;
                            if s_val[3] > METALLIC_EPS {
                                let w = tris * s_val[3] as f64;
                                f0_acc[0] += s_val[0] as f64 * w;
                                f0_acc[1] += s_val[1] as f64 * w;
                                f0_acc[2] += s_val[2] as f64 * w;
                                m_acc += s_val[3] as f64 * tris;
                                m_weight += w;
                            }
                        }
                        if total_w > 0.0 && m_weight > 0.0 {
                            let m = (m_acc / total_w) as f32;
                            if m > METALLIC_EPS {
                                [
                                    (f0_acc[0] / m_weight) as f32,
                                    (f0_acc[1] / m_weight) as f32,
                                    (f0_acc[2] / m_weight) as f32,
                                    m,
                                ]
                            } else {
                                DIELECTRIC_SURFACE
                            }
                        } else {
                            DIELECTRIC_SURFACE
                        }
                    };
                    if surf_val[3] > METALLIC_EPS {
                        has_metallic = true;
                    }
                    surf_out.extend_from_slice(&surf_val);
                }

                instances.push(Instance {
                    blas_key: (node_id, PART_SKINNED_NODE_TAG),
                    transform: world,
                    faces: posed.faces,
                    transmissive: false,
                    dynamic: true,
                    reflection_only,
                });
                continue;
            }

            let entry = self
                .meshes
                .entry(mesh_id)
                .or_insert_with(|| Snapshot::new(mesh));
            let surface_count = entry.mesh.get_surface_count();
            let meta_trans = meta_transmission_override(&instance, &trans_meta_key);
            let meta_surf = meta_surface_override(&instance, &surf_meta_key);
            let meta_surf_map = meta_surface_map(&instance, &surf_map_key);
            let override_mat = instance.get_material_override();
            let reflection_only = reflection_only_meta(&instance, &refl_only_key, false);
            let has_hit_meta = instance.has_meta(&hit_mats_key);
            let explicit_static_refl = refl_meta_key
                .as_ref()
                .and_then(|key| reflection_meta_color(&instance, key));

            // Rigid character attachments (reflection_only) or meshes with explicit rt_hit_materials
            // emit per-hit shaded vertex attributes (normals, UV-sampled albedo, metallic, roughness)
            // using a whole-mesh indexed geometry view matching BLAS primitive order 1-to-1.
            if hit_builder.is_some()
                && explicit_static_refl.is_none()
                && (reflection_only || has_hit_meta)
                && meta_trans.is_none()
            {
                let refl_color = refl_meta_key
                    .as_ref()
                    .map(|meta_key| {
                        reflection_material(
                            &instance,
                            &entry.mesh,
                            meta_key,
                            ambient,
                            &mut self.textures,
                        )
                    });
                let (static_hit, mesh_rev) = entry.read_static_hit();
                if static_hit.faces.is_empty() {
                    continue;
                }
                let faces = static_hit.faces.clone();
                if let (Some(materials), Some(col)) = (reflection_materials.as_deref_mut(), refl_color) {
                    materials.extend_from_slice(&col);
                }
                if let Some(trans_out) = transmission_materials.as_deref_mut() {
                    trans_out.extend_from_slice(&[0.0; 4]);
                }
                let surf_val = if let Some(s) = meta_surf {
                    s
                } else if let Some(ref ov) = override_mat {
                    surface_from_material(ov, &mut self.textures)
                } else if surface_count == 1 {
                    instance
                        .get_active_material(0)
                        .map(|m| surface_from_material(&m, &mut self.textures))
                        .unwrap_or(DIELECTRIC_SURFACE)
                } else {
                    DIELECTRIC_SURFACE
                };
                if surf_val[3] > METALLIC_EPS {
                    has_metallic = true;
                }
                if let Some(surf_out) = surface_materials.as_deref_mut() {
                    surf_out.extend_from_slice(&surf_val);
                }
                if let Some(hb) = hit_builder.as_deref_mut() {
                    if let Some((static_verts, flags, mat_sig)) = self.hit_materials.bake_static(
                        &instance,
                        mesh_id,
                        mesh_rev,
                        static_hit,
                        &hit_mats_key,
                        &mut self.textures,
                    ) {
                        hb.push_mesh(
                            mesh_id,
                            mesh_rev,
                            mat_sig,
                            0,
                            flags,
                            &static_hit.flat_tri_indices,
                            static_verts,
                            &static_hit.packed_normals,
                        );
                    } else {
                        hb.push_none();
                    }
                }
                instances.push(Instance {
                    blas_key: (mesh_id, PART_WHOLE_MESH),
                    transform: world,
                    faces,
                    transmissive: false,
                    dynamic: false,
                    reflection_only,
                });
                continue;
            }

            // Whole-mesh fast path: single surface, whole-mesh material_override,
            // or explicit whole-mesh transmission/surface override without a per-surface map.
            if surface_count <= 1
                || (meta_surf_map.is_none()
                    && (meta_trans.is_some() || meta_surf.is_some() || override_mat.is_some()))
            {
                let faces = entry.read();
                if faces.is_empty() {
                    continue;
                }
                let trans_rgb = if let Some(override_rgb) = meta_trans {
                    override_rgb
                } else if let Some(ref mat) = override_mat {
                    transmission_from_material(mat)
                } else if surface_count == 1 {
                    instance
                        .get_active_material(0)
                        .and_then(|mat| transmission_from_material(&mat))
                } else {
                    None
                };
                let is_trans = trans_rgb.is_some();
                has_transmissive |= is_trans;

                let surf_val = if is_trans {
                    DIELECTRIC_SURFACE
                } else if let Some(s) = meta_surf {
                    s
                } else if let Some(ref map) = meta_surf_map {
                    map.get(&0).copied().unwrap_or(DIELECTRIC_SURFACE)
                } else if let Some(ref mat) = override_mat {
                    surface_from_material(mat, &mut self.textures)
                } else if surface_count == 1 {
                    instance
                        .get_active_material(0)
                        .map(|mat| surface_from_material(&mat, &mut self.textures))
                        .unwrap_or(DIELECTRIC_SURFACE)
                } else {
                    DIELECTRIC_SURFACE
                };
                if surf_val[3] > METALLIC_EPS {
                    has_metallic = true;
                }

                if let (Some(materials), Some(meta_key)) =
                    (reflection_materials.as_deref_mut(), refl_meta_key.as_ref())
                {
                    materials.extend_from_slice(&reflection_material(
                        &instance,
                        &entry.mesh,
                        meta_key,
                        ambient,
                        &mut self.textures,
                    ));
                }
                if let Some(trans_out) = transmission_materials.as_deref_mut() {
                    if let Some([r, g, b]) = trans_rgb {
                        trans_out.extend_from_slice(&[r, g, b, 1.0]);
                    } else {
                        trans_out.extend_from_slice(&[0.0; 4]);
                    }
                }
                if let Some(surf_out) = surface_materials.as_deref_mut() {
                    surf_out.extend_from_slice(&surf_val);
                }
                if let Some(hb) = hit_builder.as_deref_mut() {
                    hb.push_none();
                }
                instances.push(Instance {
                    blas_key: (mesh_id, PART_WHOLE_MESH),
                    transform: world,
                    faces,
                    transmissive: is_trans,
                    dynamic: false,
                    reflection_only: !is_trans && reflection_only,
                });
                continue;
            }

            // Multi-surface mesh with no whole-mesh override: inspect surfaces.
            // Keep one combined dielectric opaque BLAS, splitting out transmissive surfaces
            // and metallic opaque surfaces so primary surface-ID queries get exact per-surface F0.
            let mut dielectric_surfaces = Vec::new();
            let mut metallic_surfaces: Vec<(i32, [f32; 4], Option<Gd<Material>>)> = Vec::new();
            let mut trans_surfaces: Vec<(i32, [f32; 3], Gd<Material>)> = Vec::new();

            for s in 0..surface_count {
                let mat = instance.get_active_material(s);
                if let Some(ref m) = mat {
                    if let Some(rgb) = transmission_from_material(m) {
                        trans_surfaces.push((s, rgb, m.clone()));
                        continue;
                    }
                }
                let surf_val = if let Some(s_meta) =
                    meta_surf_map.as_ref().and_then(|map| map.get(&s).copied())
                {
                    s_meta
                } else if let Some(ref m) = mat {
                    surface_from_material(m, &mut self.textures)
                } else {
                    DIELECTRIC_SURFACE
                };
                if surf_val[3] > METALLIC_EPS {
                    metallic_surfaces.push((s, surf_val, mat));
                } else {
                    dielectric_surfaces.push(s);
                }
            }

            if trans_surfaces.is_empty() && metallic_surfaces.is_empty() {
                let faces = entry.read();
                if faces.is_empty() {
                    continue;
                }
                if let (Some(materials), Some(meta_key)) =
                    (reflection_materials.as_deref_mut(), refl_meta_key.as_ref())
                {
                    materials.extend_from_slice(&reflection_material(
                        &instance,
                        &entry.mesh,
                        meta_key,
                        ambient,
                        &mut self.textures,
                    ));
                }
                if let Some(trans_out) = transmission_materials.as_deref_mut() {
                    trans_out.extend_from_slice(&[0.0; 4]);
                }
                if let Some(surf_out) = surface_materials.as_deref_mut() {
                    surf_out.extend_from_slice(&DIELECTRIC_SURFACE);
                }
                if let Some(hb) = hit_builder.as_deref_mut() {
                    hb.push_none();
                }
                instances.push(Instance {
                    blas_key: (mesh_id, PART_WHOLE_MESH),
                    transform: world,
                    faces,
                    transmissive: false,
                    dynamic: false,
                    reflection_only,
                });
                continue;
            }

            let meta_refl = refl_meta_key
                .as_ref()
                .and_then(|key| reflection_meta_color(&instance, key));

            // Emit all dielectric opaque surfaces as one combined opaque instance.
            if !dielectric_surfaces.is_empty() {
                let mut merged = Vec::new();
                for &s in &dielectric_surfaces {
                    let sf = entry.read_surface(s);
                    merged.extend_from_slice(sf.as_slice());
                }
                if !merged.is_empty() {
                    let faces = PackedVector3Array::from(merged.as_slice());
                    if let Some(materials) = reflection_materials.as_deref_mut() {
                        let color = if let Some(c) = meta_refl {
                            c
                        } else if dielectric_surfaces.len() == 1 {
                            instance
                                .get_active_material(dielectric_surfaces[0])
                                .map(|m| reflection_from_material(&m, ambient, &mut self.textures))
                                .unwrap_or([0.0; 4])
                        } else {
                            [0.0; 4]
                        };
                        materials.extend_from_slice(&color);
                    }
                    if let Some(trans_out) = transmission_materials.as_deref_mut() {
                        trans_out.extend_from_slice(&[0.0; 4]);
                    }
                    if let Some(surf_out) = surface_materials.as_deref_mut() {
                        surf_out.extend_from_slice(&DIELECTRIC_SURFACE);
                    }
                    if let Some(hb) = hit_builder.as_deref_mut() {
                        hb.push_none();
                    }
                    instances.push(Instance {
                        blas_key: (mesh_id, hash_surface_group(&dielectric_surfaces)),
                        transform: world,
                        faces,
                        transmissive: false,
                        dynamic: false,
                        reflection_only,
                    });
                }
            }

            // Emit each metallic opaque surface with its own exact (f0, metallic) entry.
            for (s, surf_val, mat) in metallic_surfaces {
                let faces = entry.read_surface(s);
                if faces.is_empty() {
                    continue;
                }
                has_metallic = true;
                if let Some(materials) = reflection_materials.as_deref_mut() {
                    let color = meta_refl.unwrap_or_else(|| {
                        mat.as_ref()
                            .map(|m| reflection_from_material(m, ambient, &mut self.textures))
                            .unwrap_or([0.0; 4])
                    });
                    materials.extend_from_slice(&color);
                }
                if let Some(trans_out) = transmission_materials.as_deref_mut() {
                    trans_out.extend_from_slice(&[0.0; 4]);
                }
                if let Some(surf_out) = surface_materials.as_deref_mut() {
                    surf_out.extend_from_slice(&surf_val);
                }
                if let Some(hb) = hit_builder.as_deref_mut() {
                    hb.push_none();
                }
                instances.push(Instance {
                    blas_key: (mesh_id, PART_METALLIC_SURFACE_TAG | (s as u64)),
                    transform: world,
                    faces,
                    transmissive: false,
                    dynamic: false,
                    reflection_only,
                });
            }

            // Emit each transmissive surface as its own transmissive TLAS instance.
            for (s, [r, g, b], mat) in trans_surfaces {
                let faces = entry.read_surface(s);
                if faces.is_empty() {
                    continue;
                }
                has_transmissive = true;
                if let Some(materials) = reflection_materials.as_deref_mut() {
                    let color = meta_refl.unwrap_or_else(|| {
                        reflection_from_material(&mat, ambient, &mut self.textures)
                    });
                    materials.extend_from_slice(&color);
                }
                if let Some(trans_out) = transmission_materials.as_deref_mut() {
                    trans_out.extend_from_slice(&[r, g, b, 1.0]);
                }
                if let Some(surf_out) = surface_materials.as_deref_mut() {
                    surf_out.extend_from_slice(&DIELECTRIC_SURFACE);
                }
                if let Some(hb) = hit_builder.as_deref_mut() {
                    hb.push_none();
                }
                instances.push(Instance {
                    blas_key: (mesh_id, PART_TRANSMISSIVE_SURFACE_TAG | (s as u64)),
                    transform: world,
                    faces,
                    transmissive: true,
                    dynamic: false,
                    reflection_only: false,
                });
            }
        }
        self.meshes
            .retain(|_, entry| std::mem::take(&mut entry.seen));
        self.skinned_meshes.retain(|_, entry| entry.is_alive());
        self.skinning.cleanup_after_frame();
        self.hit_materials.cleanup_after_frame();
        self.textures.end_frame();
        (instances, has_transmissive, has_metallic)
    }

    fn instances(&mut self, root: Gd<Node>) -> Vec<Instance> {
        self.collect_instances(root, None, None, None, None, 0.0).0
    }
}

#[godot_api]
impl RtGeometry {
    #[func]
    fn snapshot(&mut self, root: Gd<Node>) -> Gd<RtFrame> {
        let mut transmissions = Vec::new();
        let mut surfaces = Vec::new();
        let (instances, has_transmissive, has_metallic) = self.collect_instances(
            root,
            None,
            Some(&mut transmissions),
            Some(&mut surfaces),
            None,
            0.0,
        );
        let transmission_materials = if has_transmissive {
            PackedFloat32Array::from(transmissions.as_slice())
        } else {
            PackedFloat32Array::new()
        };
        let surface_materials = if has_metallic {
            PackedFloat32Array::from(surfaces.as_slice())
        } else {
            PackedFloat32Array::new()
        };
        Gd::from_init_fn(|base| RtFrame {
            base,
            instances,
            reflection_materials: PackedFloat32Array::new(),
            transmission_materials,
            has_transmissive,
            surface_materials,
            has_metallic,
            has_hit_attributes: false,
            hit_instances: PackedByteArray::new(),
            hit_indices: PackedByteArray::new(),
            hit_vertices: PackedByteArray::new(),
            hit_topology_version: 0,
            hit_vertices_version: 0,
        })
    }

    #[func]
    fn snapshot_with_materials(&mut self, root: Gd<Node>, ambient: f32) -> Gd<RtFrame> {
        let mut materials = Vec::new();
        let mut transmissions = Vec::new();
        let mut surfaces = Vec::new();
        let mut hit_builder = hit_shading::HitBufferBuilder::default();
        let (instances, has_transmissive, has_metallic) = self.collect_instances(
            root,
            Some(&mut materials),
            Some(&mut transmissions),
            Some(&mut surfaces),
            Some(&mut hit_builder),
            ambient.clamp(0.0, 1.0),
        );
        let reflection_materials = PackedFloat32Array::from(materials.as_slice());
        let transmission_materials = if has_transmissive {
            PackedFloat32Array::from(transmissions.as_slice())
        } else {
            PackedFloat32Array::new()
        };
        let surface_materials = if has_metallic {
            PackedFloat32Array::from(surfaces.as_slice())
        } else {
            PackedFloat32Array::new()
        };
        let (
            has_hit_attributes,
            hit_instances,
            hit_indices,
            hit_vertices,
            hit_topology_version,
            hit_vertices_version,
        ) = hit_builder.finish();
        Gd::from_init_fn(|base| RtFrame {
            base,
            instances,
            reflection_materials,
            transmission_materials,
            has_transmissive,
            surface_materials,
            has_metallic,
            has_hit_attributes,
            hit_instances,
            hit_indices,
            hit_vertices,
            hit_topology_version,
            hit_vertices_version,
        })
    }

    /// Zero-stall CPU texture linear-RGB average (reads ImageTexture RAM or .ctex mip directly).
    /// Returns Color(0, 0, 0, 0) when unavailable.
    #[func]
    fn sample_texture_linear(&mut self, texture: Gd<Texture2D>) -> Color {
        match self.textures.mean_linear_rgb(&texture) {
            Some([r, g, b]) => Color::from_rgba(r, g, b, 1.0),
            None => Color::from_rgba(0.0, 0.0, 0.0, 0.0),
        }
    }

    /// Zero-stall CPU texture raw channel mean (RGBA) for non-color metallic/roughness maps.
    #[func]
    fn sample_texture_raw(&mut self, texture: Gd<Texture2D>) -> Color {
        match self.textures.sample(&texture) {
            Some(s) => Color::from_rgba(s.mean_raw[0], s.mean_raw[1], s.mean_raw[2], s.mean_raw[3]),
            None => Color::from_rgba(0.0, 0.0, 0.0, 0.0),
        }
    }

    #[func]
    fn collect_faces(&mut self, root: Gd<Node>) -> PackedVector3Array {
        let mut vertices = Vec::new();
        for inst in self.instances(root) {
            vertices.extend(inst.faces.as_slice().iter().map(|p| inst.transform * *p));
        }
        PackedVector3Array::from(vertices.as_slice())
    }

    #[func]
    fn is_supported(&self) -> bool {
        query::supported()
    }

    /// Capability marker checked by hosts before submitting rt_skin / rt_skeleton proxies.
    #[func]
    fn supports_skinned_proxies(&self) -> bool {
        true
    }

    /// Capability marker checked by hosts before submitting rt_hit_materials per-hit shading data.
    #[func]
    fn supports_hit_shading(&self) -> bool {
        true
    }

    #[func]
    fn cache_stats(&self) -> PackedInt64Array {
        PackedInt64Array::from(&self.cache.stats())
    }

    /// Cumulative skinning diagnostics: [rest_extractions, rest_cache_hits, bind_rebuilds,
    /// pose_rebuilds, pose_cache_hits]. Reset by clear_cache().
    #[func]
    fn skinning_stats(&self) -> PackedInt64Array {
        PackedInt64Array::from(&[
            self.skinned_rest_extractions,
            self.skinned_rest_cache_hits,
            self.skinning.bind_rebuilds,
            self.skinning.pose_rebuilds,
            self.skinning.pose_cache_hits,
        ])
    }

    #[func]
    fn clear_cache(&mut self) {
        self.meshes.clear();
        self.skinned_meshes.clear();
        self.skinned_rest_extractions = 0;
        self.skinned_rest_cache_hits = 0;
        self.skinning.clear();
        self.hit_materials.clear();
        self.textures.clear();
        self.cache = Default::default();
    }

    #[func]
    fn trace_depth(
        &mut self,
        root: Gd<Node>,
        origin: Vector3,
        span: f32,
        size: u32,
    ) -> PackedFloat32Array {
        let instances = self.instances(root);
        match self.cache.trace(instances, origin, span, size) {
            Ok(depth) => depth,
            Err(message) => {
                godot_warn!("{message}");
                PackedFloat32Array::new()
            }
        }
    }
}
