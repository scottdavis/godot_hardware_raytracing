use crate::skinning::{SkinnedMeshData, compute_smooth_normals, oct_encode_snorm2x16};
use crate::texture::{DetailTexture, TextureCache, extract_channel};
use godot::classes::{
    ArrayMesh, BaseMaterial3D, Material, Mesh, MeshInstance3D, Texture2D,
    base_material_3d::{CullMode, Feature, ShadingMode, TextureChannel, TextureParam},
    mesh::{ArrayType, PrimitiveType},
};
use godot::prelude::*;
use std::collections::HashMap;

pub(crate) const HIT_MATERIALS_META: &str = "rt_hit_materials";
const MAX_HIT_MAT_CACHE: usize = 128;

pub(crate) const HIT_FLAG_VALID: u32 = 1 << 0;
pub(crate) const HIT_FLAG_DOUBLE_SIDED: u32 = 1 << 1;

pub(crate) fn f32_to_f16(value: f32) -> u16 {
    if !value.is_finite() {
        return 0;
    }
    let bits = value.to_bits();
    let sign = ((bits >> 16) & 0x8000) as u16;
    let exp = ((bits >> 23) & 0xff) as i32;
    let mant = bits & 0x007f_ffff;
    if exp == 0 {
        return sign;
    }
    let half_exp = exp - 127 + 15;
    if half_exp >= 31 {
        // Clamp to max finite f16 (65504.0) instead of Inf.
        return sign | 0x7bff;
    }
    if half_exp <= 0 {
        if half_exp < -10 {
            return sign;
        }
        let m = (mant | 0x0080_0000) >> (1 - half_exp + 13);
        return sign | (m as u16);
    }
    sign | ((half_exp as u16) << 10) | ((mant >> 13) as u16)
}

pub(crate) fn pack_half2x16(a: f32, b: f32) -> u32 {
    (f32_to_f16(a) as u32) | ((f32_to_f16(b) as u32) << 16)
}

fn linear_to_srgb_channel(c: f32) -> f32 {
    let c = if c.is_finite() { c.clamp(0.0, 1.0) } else { 0.0 };
    if c <= 0.0031308 {
        c * 12.92
    } else {
        1.055 * c.powf(1.0 / 2.4) - 0.055
    }
}

fn srgb_to_linear_channel(c: f32) -> f32 {
    let c = if c.is_finite() { c.clamp(0.0, 1.0) } else { 0.0 };
    if c <= 0.04045 {
        c / 12.92
    } else {
        ((c + 0.055) / 1.055).powf(2.4)
    }
}

pub(crate) fn pack_unorm4x8(a: f32, b: f32, c: f32, d: f32) -> u32 {
    let q = |v: f32| -> u32 {
        let clamped = if v.is_finite() { v.clamp(0.0, 1.0) } else { 0.0 };
        (clamped * 255.0).round() as u32
    };
    q(a) | (q(b) << 8) | (q(c) << 16) | (q(d) << 24)
}

fn fnv1a_u64(hash: &mut u64, v: u64) {
    *hash ^= v;
    *hash = hash.wrapping_mul(0x100000001b3);
}

fn fnv1a_f32(hash: &mut u64, v: f32) {
    let clean = if v.is_finite() && v != 0.0 { v } else { 0.0 };
    fnv1a_u64(hash, clean.to_bits() as u64);
}

pub(crate) struct StaticHitSurface {
    pub surface_index: i32,
    pub vert_count: usize,
    pub uvs: Vec<Vector2>,
}

pub(crate) struct StaticHitMeshData {
    pub surfaces: Vec<StaticHitSurface>,
    pub flat_tri_indices: Vec<u32>,
    pub packed_normals: Vec<u32>,
    pub total_verts: usize,
    pub faces: PackedVector3Array,
}

impl StaticHitMeshData {
    pub fn extract(mesh: &Gd<Mesh>) -> Self {
        let surface_count = mesh.get_surface_count();
        let array_mesh = mesh.clone().try_cast::<ArrayMesh>().ok();
        let mut surfaces = Vec::with_capacity(surface_count.max(0) as usize);
        let mut flat_tri_indices = Vec::new();
        let mut packed_normals = Vec::new();
        let mut face_verts = Vec::new();
        let mut total_verts = 0usize;

        for s in 0..surface_count {
            let primitive = array_mesh
                .as_ref()
                .map(|am| am.surface_get_primitive_type(s))
                .unwrap_or(PrimitiveType::TRIANGLES);
            if primitive != PrimitiveType::TRIANGLES && primitive != PrimitiveType::TRIANGLE_STRIP {
                continue;
            }
            let arrays = mesh.surface_get_arrays(s);
            let v_slot = ArrayType::VERTEX.ord() as usize;
            if arrays.len() <= v_slot {
                continue;
            }
            let Ok(verts_arr) = arrays.at(v_slot).try_to::<PackedVector3Array>() else {
                continue;
            };
            let verts = verts_arr.as_slice();
            if verts.len() < 3 {
                continue;
            }
            let vert_count = verts.len();

            let idx_slot = ArrayType::INDEX.ord() as usize;
            let raw_indices = if arrays.len() > idx_slot {
                arrays
                    .at(idx_slot)
                    .try_to::<PackedInt32Array>()
                    .ok()
                    .filter(|arr| !arr.is_empty())
            } else {
                None
            };

            let mut indices = Vec::new();
            let push_tri = |out: &mut Vec<u32>, i0: usize, i1: usize, i2: usize| {
                if i0 < vert_count
                    && i1 < vert_count
                    && i2 < vert_count
                    && verts[i0].is_finite()
                    && verts[i1].is_finite()
                    && verts[i2].is_finite()
                {
                    out.push(i0 as u32);
                    out.push(i1 as u32);
                    out.push(i2 as u32);
                }
            };

            if let Some(idx_arr) = raw_indices {
                let idx = idx_arr.as_slice();
                if primitive == PrimitiveType::TRIANGLES {
                    indices.reserve(idx.len());
                    for tri in idx.chunks_exact(3) {
                        if tri[0] >= 0 && tri[1] >= 0 && tri[2] >= 0 {
                            push_tri(&mut indices, tri[0] as usize, tri[1] as usize, tri[2] as usize);
                        }
                    }
                } else {
                    indices.reserve(idx.len().saturating_sub(2) * 3);
                    for i in 0..idx.len().saturating_sub(2) {
                        let (a, b, c) = if i % 2 == 0 {
                            (idx[i], idx[i + 1], idx[i + 2])
                        } else {
                            (idx[i + 1], idx[i], idx[i + 2])
                        };
                        if a >= 0 && b >= 0 && c >= 0 {
                            push_tri(&mut indices, a as usize, b as usize, c as usize);
                        }
                    }
                }
            } else if primitive == PrimitiveType::TRIANGLES {
                indices.reserve(vert_count);
                for i in (0..vert_count - (vert_count % 3)).step_by(3) {
                    push_tri(&mut indices, i, i + 1, i + 2);
                }
            } else {
                indices.reserve(vert_count.saturating_sub(2) * 3);
                for i in 0..vert_count.saturating_sub(2) {
                    if i % 2 == 0 {
                        push_tri(&mut indices, i, i + 1, i + 2);
                    } else {
                        push_tri(&mut indices, i + 1, i, i + 2);
                    }
                }
            }

            if indices.is_empty() {
                continue;
            }

            let n_slot = ArrayType::NORMAL.ord() as usize;
            let normals = if arrays.len() > n_slot {
                if let Ok(nrm_arr) = arrays.at(n_slot).try_to::<PackedVector3Array>() {
                    let ns = nrm_arr.as_slice();
                    if ns.len() == vert_count {
                        ns.to_vec()
                    } else {
                        compute_smooth_normals(verts, &indices)
                    }
                } else {
                    compute_smooth_normals(verts, &indices)
                }
            } else {
                compute_smooth_normals(verts, &indices)
            };

            let uv_slot = ArrayType::TEX_UV.ord() as usize;
            let uvs = if arrays.len() > uv_slot {
                if let Ok(uv_arr) = arrays.at(uv_slot).try_to::<PackedVector2Array>() {
                    let us = uv_arr.as_slice();
                    if us.len() == vert_count {
                        us.iter()
                            .map(|u| if u.is_finite() { *u } else { Vector2::ZERO })
                            .collect()
                    } else {
                        Vec::new()
                    }
                } else {
                    Vec::new()
                }
            } else {
                Vec::new()
            };

            let base = total_verts as u32;
            packed_normals.reserve(vert_count);
            for &n in &normals {
                packed_normals.push(oct_encode_snorm2x16(n));
            }
            flat_tri_indices.reserve(indices.len());
            face_verts.reserve(indices.len());
            for &idx in &indices {
                flat_tri_indices.push(base + idx);
                face_verts.push(verts[idx as usize]);
            }
            total_verts += vert_count;
            surfaces.push(StaticHitSurface {
                surface_index: s,
                vert_count,
                uvs,
            });
        }

        Self {
            surfaces,
            flat_tri_indices,
            packed_normals,
            total_verts,
            faces: PackedVector3Array::from(face_verts.as_slice()),
        }
    }
}

#[derive(Clone)]
struct ResolvedSurfaceMat {
    valid: bool,
    albedo_lin: [f32; 3],
    albedo_tex: Option<(i64, u64)>,
    metallic: f32,
    metallic_tex: Option<(i64, u64)>,
    metallic_channel: TextureChannel,
    roughness: f32,
    roughness_tex: Option<(i64, u64)>,
    roughness_channel: TextureChannel,
    emission_lin: [f32; 3],
    emission_tex: Option<(i64, u64)>,
    double_sided: bool,
    unshaded: bool,
}

impl Default for ResolvedSurfaceMat {
    fn default() -> Self {
        Self {
            valid: false,
            albedo_lin: [0.0; 3],
            albedo_tex: None,
            metallic: 0.0,
            metallic_tex: None,
            metallic_channel: TextureChannel::RED,
            roughness: 0.7,
            roughness_tex: None,
            roughness_channel: TextureChannel::RED,
            emission_lin: [0.0; 3],
            emission_tex: None,
            double_sided: false,
            unshaded: false,
        }
    }
}

impl ResolvedSurfaceMat {
    fn hash_into(&self, hash: &mut u64) {
        fnv1a_u64(hash, self.valid as u64);
        if !self.valid {
            return;
        }
        for c in self.albedo_lin {
            fnv1a_f32(hash, c);
        }
        if let Some((id, rev)) = self.albedo_tex {
            fnv1a_u64(hash, id as u64);
            fnv1a_u64(hash, rev);
        } else {
            fnv1a_u64(hash, 0);
        }
        fnv1a_f32(hash, self.metallic);
        if let Some((id, rev)) = self.metallic_tex {
            fnv1a_u64(hash, id as u64);
            fnv1a_u64(hash, rev);
            fnv1a_u64(hash, self.metallic_channel.ord() as u64);
        } else {
            fnv1a_u64(hash, 0);
        }
        fnv1a_f32(hash, self.roughness);
        if let Some((id, rev)) = self.roughness_tex {
            fnv1a_u64(hash, id as u64);
            fnv1a_u64(hash, rev);
            fnv1a_u64(hash, self.roughness_channel.ord() as u64);
        } else {
            fnv1a_u64(hash, 0);
        }
        for c in self.emission_lin {
            fnv1a_f32(hash, c);
        }
        if let Some((id, rev)) = self.emission_tex {
            fnv1a_u64(hash, id as u64);
            fnv1a_u64(hash, rev);
        } else {
            fnv1a_u64(hash, 0);
        }
        fnv1a_u64(
            hash,
            (self.double_sided as u64) | ((self.unshaded as u64) << 1),
        );
    }

    fn bake_surface_vertices(
        &self,
        vert_count: usize,
        uvs: &[Vector2],
        textures: &TextureCache,
        out: &mut Vec<[u32; 3]>,
    ) {
        if !self.valid {
            out.extend(std::iter::repeat_n([0, 0, pack_half2x16(0.0, 1.0)], vert_count));
            return;
        }
        let alb_det: Option<&DetailTexture> =
            self.albedo_tex.and_then(|(id, _)| textures.get_detail(id));
        let met_det: Option<&DetailTexture> =
            self.metallic_tex.and_then(|(id, _)| textures.get_detail(id));
        let rgh_det: Option<&DetailTexture> =
            self.roughness_tex.and_then(|(id, _)| textures.get_detail(id));
        let emi_det: Option<&DetailTexture> =
            self.emission_tex.and_then(|(id, _)| textures.get_detail(id));
        let has_uv = uvs.len() == vert_count;

        for v in 0..vert_count {
            let uv = if has_uv { uvs[v] } else { Vector2::ZERO };

            let mut ar = self.albedo_lin[0];
            let mut ag = self.albedo_lin[1];
            let mut ab = self.albedo_lin[2];
            if let Some(tex) = alb_det {
                let srgb = tex.sample_uv_bilinear(uv.x, uv.y);
                ar *= srgb_to_linear_channel(srgb[0]);
                ag *= srgb_to_linear_channel(srgb[1]);
                ab *= srgb_to_linear_channel(srgb[2]);
            }

            let mut met = self.metallic;
            if let Some(tex) = met_det {
                let raw = tex.sample_uv_bilinear(uv.x, uv.y);
                met = (met * extract_channel(raw, self.metallic_channel)).clamp(0.0, 1.0);
            }

            let mut rgh = self.roughness;
            if let Some(tex) = rgh_det {
                let raw = tex.sample_uv_bilinear(uv.x, uv.y);
                rgh = (rgh * extract_channel(raw, self.roughness_channel)).clamp(0.04, 1.0);
            } else {
                rgh = rgh.clamp(0.04, 1.0);
            }

            let mut er = self.emission_lin[0];
            let mut eg = self.emission_lin[1];
            let mut eb = self.emission_lin[2];
            if let Some(tex) = emi_det {
                let srgb = tex.sample_uv_bilinear(uv.x, uv.y);
                er *= srgb_to_linear_channel(srgb[0]);
                eg *= srgb_to_linear_channel(srgb[1]);
                eb *= srgb_to_linear_channel(srgb[2]);
            }

            // Encode albedo as sRGB unorm8 for perceptual dark-tone accuracy; shader decodes to linear.
            let w0 = pack_unorm4x8(
                linear_to_srgb_channel(ar),
                linear_to_srgb_channel(ag),
                linear_to_srgb_channel(ab),
                met,
            );
            let w1 = pack_half2x16(er.max(0.0), eg.max(0.0));
            // Negative roughness encodes unshaded flag per vertex without extra storage.
            let signed_rgh = if self.unshaded { -rgh } else { rgh };
            let w2 = pack_half2x16(eb.max(0.0), signed_rgh);
            out.push([w0, w1, w2]);
        }
    }
}

fn color_linear_nonneg(color: Color) -> [f32; 3] {
    if color.r.is_finite() && color.g.is_finite() && color.b.is_finite() {
        [color.r.max(0.0), color.g.max(0.0), color.b.max(0.0)]
    } else {
        [0.0; 3]
    }
}

fn resolve_from_dict(
    dict: &VarDictionary,
    textures: &mut TextureCache,
    any_deferred: &mut bool,
) -> ResolvedSurfaceMat {
    let mut out = ResolvedSurfaceMat {
        valid: true,
        albedo_lin: [1.0, 1.0, 1.0],
        ..Default::default()
    };
    if let Some(val) = dict.get("albedo") {
        if let Ok(col) = val.try_to::<Color>() {
            out.albedo_lin = color_linear_nonneg(col);
        }
    }
    if let Some(val) = dict.get("albedo_texture") {
        if let Ok(tex) = val.try_to::<Gd<Texture2D>>() {
            let (key, def) = textures.ensure_detail(&tex);
            *any_deferred |= def;
            out.albedo_tex = key;
        }
    }
    if let Some(val) = dict.get("metallic") {
        if let Ok(m) = val.try_to::<f64>() {
            if m.is_finite() {
                out.metallic = (m as f32).clamp(0.0, 1.0);
            }
        }
    }
    if let Some(val) = dict.get("roughness") {
        if let Ok(r) = val.try_to::<f64>() {
            if r.is_finite() {
                out.roughness = (r as f32).clamp(0.04, 1.0);
            }
        }
    }
    if let Some(val) = dict.get("emission") {
        if let Ok(col) = val.try_to::<Color>() {
            out.emission_lin = color_linear_nonneg(col);
        }
    }
    if let Some(val) = dict.get("emission_texture") {
        if let Ok(tex) = val.try_to::<Gd<Texture2D>>() {
            let (key, def) = textures.ensure_detail(&tex);
            *any_deferred |= def;
            out.emission_tex = key;
        }
    }
    if let Some(val) = dict.get("double_sided") {
        if let Ok(ds) = val.try_to::<bool>() {
            out.double_sided = ds;
        }
    }
    if let Some(val) = dict.get("unshaded") {
        if let Ok(un) = val.try_to::<bool>() {
            out.unshaded = un;
        }
    }
    out
}

fn resolve_from_material(
    mat: &Gd<Material>,
    textures: &mut TextureCache,
    any_deferred: &mut bool,
) -> ResolvedSurfaceMat {
    let Ok(base) = mat.clone().try_cast::<BaseMaterial3D>() else {
        return ResolvedSurfaceMat::default();
    };
    let albedo_srgb = base.get_albedo();
    let albedo_lin = if albedo_srgb.r.is_finite()
        && albedo_srgb.g.is_finite()
        && albedo_srgb.b.is_finite()
    {
        let lin = Color::from_rgb(
            albedo_srgb.r.max(0.0),
            albedo_srgb.g.max(0.0),
            albedo_srgb.b.max(0.0),
        )
        .srgb_to_linear();
        [lin.r.max(0.0), lin.g.max(0.0), lin.b.max(0.0)]
    } else {
        [0.0; 3]
    };

    let albedo_tex = base.get_texture(TextureParam::ALBEDO).and_then(|t| {
        let (key, def) = textures.ensure_detail(&t);
        *any_deferred |= def;
        key
    });
    let metallic = base.get_metallic();
    let metallic = if metallic.is_finite() {
        metallic.clamp(0.0, 1.0)
    } else {
        0.0
    };
    let metallic_tex = if metallic > 0.001 {
        base.get_texture(TextureParam::METALLIC).and_then(|t| {
            let (key, def) = textures.ensure_detail(&t);
            *any_deferred |= def;
            key
        })
    } else {
        None
    };
    let roughness = base.get_roughness();
    let roughness = if roughness.is_finite() {
        roughness.clamp(0.04, 1.0)
    } else {
        0.7
    };
    let roughness_tex = base.get_texture(TextureParam::ROUGHNESS).and_then(|t| {
        let (key, def) = textures.ensure_detail(&t);
        *any_deferred |= def;
        key
    });

    let mut emission_lin = [0.0_f32; 3];
    let mut emission_tex = None;
    if base.get_feature(Feature::EMISSION) {
        let energy = base.get_emission_energy_multiplier();
        if energy.is_finite() && energy > 0.0 {
            let em = base.get_emission();
            if em.r.is_finite() && em.g.is_finite() && em.b.is_finite() {
                let lin = Color::from_rgb(em.r.max(0.0), em.g.max(0.0), em.b.max(0.0))
                    .srgb_to_linear();
                emission_lin = [
                    (lin.r.max(0.0) * energy).min(65504.0),
                    (lin.g.max(0.0) * energy).min(65504.0),
                    (lin.b.max(0.0) * energy).min(65504.0),
                ];
                emission_tex = base.get_texture(TextureParam::EMISSION).and_then(|t| {
                    let (key, def) = textures.ensure_detail(&t);
                    *any_deferred |= def;
                    key
                });
            }
        }
    }

    ResolvedSurfaceMat {
        valid: true,
        albedo_lin,
        albedo_tex,
        metallic,
        metallic_tex,
        metallic_channel: base.get_metallic_texture_channel(),
        roughness,
        roughness_tex,
        roughness_channel: base.get_roughness_texture_channel(),
        emission_lin,
        emission_tex,
        double_sided: base.get_cull_mode() == CullMode::DISABLED,
        unshaded: base.get_shading_mode() == ShadingMode::UNSHADED,
    }
}

fn meta_hit_materials(
    instance: &MeshInstance3D,
    meta_key: &StringName,
) -> Option<HashMap<i32, VarDictionary>> {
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
        if let (Ok(idx), Ok(sub)) = (k.try_to::<i64>(), v.try_to::<VarDictionary>()) {
            out.insert(idx as i32, sub);
        }
    }
    if out.is_empty() { None } else { Some(out) }
}

struct CachedBakedMaterial {
    node_id: InstanceId,
    mesh_id: i64,
    mesh_revision: u64,
    sig_hash: u64,
    flags: u32,
    verts: Vec<[u32; 3]>,
    last_used: u64,
}

#[derive(Default)]
pub(crate) struct HitMaterialCache {
    entries: HashMap<i64, CachedBakedMaterial>,
    use_tick: u64,
}

impl HitMaterialCache {
    pub fn clear(&mut self) {
        self.entries.clear();
    }

    pub fn cleanup_after_frame(&mut self) {
        self.entries
            .retain(|_, e| Gd::<MeshInstance3D>::try_from_instance_id(e.node_id).is_ok());
    }

    fn next_tick(&mut self) -> u64 {
        self.use_tick = self.use_tick.wrapping_add(1);
        self.use_tick
    }

    fn evict_if_full(&mut self) {
        if self.entries.len() < MAX_HIT_MAT_CACHE {
            return;
        }
        self.cleanup_after_frame();
        if self.entries.len() >= MAX_HIT_MAT_CACHE {
            if let Some(oldest) = self
                .entries
                .iter()
                .min_by_key(|(_, e)| e.last_used)
                .map(|(k, _)| *k)
            {
                self.entries.remove(&oldest);
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn bake_skinned(
        &mut self,
        instance: &Gd<MeshInstance3D>,
        mesh_id: i64,
        mesh_revision: u64,
        mesh_data: &SkinnedMeshData,
        hit_meta_key: &StringName,
        textures: &mut TextureCache,
    ) -> Option<(&[[u32; 3]], u32, u64)> {
        let mut surf_specs: Vec<(usize, &[Vector2], i32)> =
            Vec::with_capacity(mesh_data.surfaces.len());
        for s in &mesh_data.surfaces {
            surf_specs.push((s.rest_verts.len(), s.uvs.as_slice(), s.surface_index));
        }
        self.bake_common(
            instance,
            mesh_id,
            mesh_revision,
            mesh_data.total_verts,
            &surf_specs,
            hit_meta_key,
            textures,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn bake_static(
        &mut self,
        instance: &Gd<MeshInstance3D>,
        mesh_id: i64,
        mesh_revision: u64,
        mesh_data: &StaticHitMeshData,
        hit_meta_key: &StringName,
        textures: &mut TextureCache,
    ) -> Option<(&[[u32; 3]], u32, u64)> {
        let mut surf_specs: Vec<(usize, &[Vector2], i32)> =
            Vec::with_capacity(mesh_data.surfaces.len());
        for s in &mesh_data.surfaces {
            surf_specs.push((s.vert_count, s.uvs.as_slice(), s.surface_index));
        }
        self.bake_common(
            instance,
            mesh_id,
            mesh_revision,
            mesh_data.total_verts,
            &surf_specs,
            hit_meta_key,
            textures,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn bake_common(
        &mut self,
        instance: &Gd<MeshInstance3D>,
        mesh_id: i64,
        mesh_revision: u64,
        total_verts: usize,
        surf_specs: &[(usize, &[Vector2], i32)],
        hit_meta_key: &StringName,
        textures: &mut TextureCache,
    ) -> Option<(&[[u32; 3]], u32, u64)> {
        if total_verts == 0 || surf_specs.is_empty() {
            return None;
        }
        let meta_map = meta_hit_materials(instance, hit_meta_key);
        let override_mat = instance.get_material_override();
        let mut any_deferred = false;
        let mut resolved = Vec::with_capacity(surf_specs.len());
        let mut any_valid = false;
        let mut any_double_sided = false;
        let mut sig_hash: u64 = 0xcbf29ce484222325;

        for &(_, _, surf_idx) in surf_specs {
            let mat = if let Some(dict) = meta_map.as_ref().and_then(|m| m.get(&surf_idx)) {
                resolve_from_dict(dict, textures, &mut any_deferred)
            } else if let Some(ref ov) = override_mat {
                resolve_from_material(ov, textures, &mut any_deferred)
            } else if let Some(active) = instance.get_active_material(surf_idx) {
                resolve_from_material(&active, textures, &mut any_deferred)
            } else {
                ResolvedSurfaceMat::default()
            };
            any_valid |= mat.valid;
            any_double_sided |= mat.double_sided;
            mat.hash_into(&mut sig_hash);
            resolved.push(mat);
        }

        if !any_valid {
            return None;
        }

        let node_inst_id = instance.instance_id();
        let node_id = node_inst_id.to_i64();
        let tick = self.next_tick();
        let flags = HIT_FLAG_VALID | if any_double_sided { HIT_FLAG_DOUBLE_SIDED } else { 0 };

        if !any_deferred {
            if let Some(entry) = self.entries.get_mut(&node_id) {
                if entry.mesh_id == mesh_id
                    && entry.mesh_revision == mesh_revision
                    && entry.sig_hash == sig_hash
                    && entry.verts.len() == total_verts
                {
                    entry.last_used = tick;
                    let cached = self.entries.get(&node_id).unwrap();
                    return Some((cached.verts.as_slice(), cached.flags, cached.sig_hash));
                }
            }
        }

        let mut verts = Vec::with_capacity(total_verts);
        for (mat, &(vcount, uvs, _)) in resolved.iter().zip(surf_specs.iter()) {
            mat.bake_surface_vertices(vcount, uvs, textures, &mut verts);
        }
        if verts.len() != total_verts {
            return None;
        }

        self.evict_if_full();
        self.entries.insert(
            node_id,
            CachedBakedMaterial {
                node_id: node_inst_id,
                mesh_id,
                mesh_revision,
                sig_hash: if any_deferred { 0 } else { sig_hash },
                flags,
                verts,
                last_used: tick,
            },
        );
        let stored = self.entries.get(&node_id).unwrap();
        Some((stored.verts.as_slice(), stored.flags, sig_hash))
    }
}

pub(crate) struct HitBufferBuilder {
    instances: Vec<u32>,
    indices: Vec<u32>,
    vertices: Vec<u32>,
    has_any: bool,
    topology_hash: u64,
    vertices_hash: u64,
}

impl Default for HitBufferBuilder {
    fn default() -> Self {
        Self {
            instances: Vec::new(),
            indices: Vec::new(),
            vertices: Vec::new(),
            has_any: false,
            topology_hash: 0xcbf29ce484222325,
            vertices_hash: 0xcbf29ce484222325,
        }
    }
}

impl HitBufferBuilder {
    pub fn push_none(&mut self) {
        self.instances.extend_from_slice(&[u32::MAX, 0, 0, 0]);
        fnv1a_u64(&mut self.topology_hash, u64::MAX);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn push_mesh(
        &mut self,
        mesh_id: i64,
        mesh_revision: u64,
        mat_sig_hash: u64,
        pose_hash: u64,
        flags: u32,
        flat_tri_indices: &[u32],
        static_verts: &[[u32; 3]],
        packed_normals: &[u32],
    ) {
        if flat_tri_indices.is_empty()
            || !flat_tri_indices.len().is_multiple_of(3)
            || static_verts.is_empty()
            || static_verts.len() != packed_normals.len()
        {
            self.push_none();
            return;
        }
        let idx_off = self.indices.len() as u32;
        let tri_count = (flat_tri_indices.len() / 3) as u32;
        let vert_off = (self.vertices.len() / 4) as u32;

        self.instances
            .extend_from_slice(&[idx_off, tri_count, vert_off, flags]);
        self.indices.extend_from_slice(flat_tri_indices);
        self.vertices.reserve(static_verts.len() * 4);
        for (sv, &nrm) in static_verts.iter().zip(packed_normals.iter()) {
            self.vertices.push(sv[0]);
            self.vertices.push(sv[1]);
            self.vertices.push(sv[2]);
            self.vertices.push(nrm);
        }
        self.has_any = true;

        fnv1a_u64(&mut self.topology_hash, mesh_id as u64);
        fnv1a_u64(&mut self.topology_hash, mesh_revision);
        fnv1a_u64(&mut self.topology_hash, idx_off as u64);
        fnv1a_u64(&mut self.topology_hash, tri_count as u64);
        fnv1a_u64(&mut self.topology_hash, vert_off as u64);
        fnv1a_u64(&mut self.topology_hash, flags as u64);

        fnv1a_u64(&mut self.vertices_hash, mesh_id as u64);
        fnv1a_u64(&mut self.vertices_hash, mesh_revision);
        fnv1a_u64(&mut self.vertices_hash, mat_sig_hash);
        fnv1a_u64(&mut self.vertices_hash, pose_hash);
    }

    pub fn finish(self) -> (bool, PackedByteArray, PackedByteArray, PackedByteArray, i64, i64) {
        if !self.has_any {
            return (
                false,
                PackedByteArray::new(),
                PackedByteArray::new(),
                PackedByteArray::new(),
                0,
                0,
            );
        }
        let mut topo = self.topology_hash;
        fnv1a_u64(&mut topo, self.instances.len() as u64);
        fnv1a_u64(&mut topo, self.indices.len() as u64);
        let mut vhash = self.vertices_hash;
        fnv1a_u64(&mut vhash, topo);
        fnv1a_u64(&mut vhash, self.vertices.len() as u64);

        let to_bytes = |slice: &[u32]| -> PackedByteArray {
            let mut out = Vec::with_capacity(slice.len() * 4);
            for &word in slice {
                out.extend_from_slice(&word.to_le_bytes());
            }
            PackedByteArray::from(out.as_slice())
        };

        (
            true,
            to_bytes(&self.instances),
            to_bytes(&self.indices),
            to_bytes(&self.vertices),
            topo as i64,
            vhash as i64,
        )
    }
}
