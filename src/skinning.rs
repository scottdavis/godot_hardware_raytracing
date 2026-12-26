use godot::classes::{
    ArrayMesh, Mesh, MeshInstance3D, Skeleton3D, SkeletonModifier3D, Skin,
    mesh::{ArrayType, BlendShapeMode, PrimitiveType},
};
use godot::prelude::*;
use std::{
    cell::{Cell, RefCell},
    collections::HashMap,
    rc::Rc,
};

const MAX_BIND_MAP_CACHE: usize = 64;
const MAX_SKINNED_NODE_CACHE: usize = 64;
const MAX_SKELETON_WATCHERS: usize = 16;

pub(crate) fn oct_encode_snorm2x16(n: Vector3) -> u32 {
    let len2 = n.length_squared();
    let n = if len2 > 1e-12 && n.is_finite() {
        n / len2.sqrt()
    } else {
        Vector3::UP
    };
    let l1 = n.x.abs() + n.y.abs() + n.z.abs();
    let (mut ex, mut ey) = if l1 > 1e-6 {
        (n.x / l1, n.y / l1)
    } else {
        (0.0, 0.0)
    };
    if n.z < 0.0 {
        let sx = if ex >= 0.0 { 1.0 } else { -1.0 };
        let sy = if ey >= 0.0 { 1.0 } else { -1.0 };
        let nx = (1.0 - ey.abs()) * sx;
        let ny = (1.0 - ex.abs()) * sy;
        ex = nx;
        ey = ny;
    }
    let qx = (ex.clamp(-1.0, 1.0) * 32767.0).round() as i16 as u16 as u32;
    let qy = (ey.clamp(-1.0, 1.0) * 32767.0).round() as i16 as u16 as u32;
    qx | (qy << 16)
}

pub(crate) fn compute_smooth_normals(verts: &[Vector3], indices: &[u32]) -> Vec<Vector3> {
    let mut normals = vec![Vector3::ZERO; verts.len()];
    for tri in indices.chunks_exact(3) {
        let (i0, i1, i2) = (tri[0] as usize, tri[1] as usize, tri[2] as usize);
        if i0 < verts.len() && i1 < verts.len() && i2 < verts.len() {
            let e1 = verts[i1] - verts[i0];
            let e2 = verts[i2] - verts[i0];
            // Godot uses clockwise front faces in surface arrays; match right-handed outward normal.
            let fnrm = e2.cross(e1);
            if fnrm.is_finite() {
                normals[i0] += fnrm;
                normals[i1] += fnrm;
                normals[i2] += fnrm;
            }
        }
    }
    for n in &mut normals {
        let len2 = n.length_squared();
        if len2 > 1e-12 && n.is_finite() {
            *n /= len2.sqrt();
        } else {
            *n = Vector3::UP;
        }
    }
    normals
}

pub(crate) struct SkinnedSurface {
    pub surface_index: i32,
    pub rest_verts: Vec<Vector3>,
    pub rest_normals: Vec<Vector3>,
    pub uvs: Vec<Vector2>,
    pub bones: Vec<u16>,
    pub weights: Vec<f32>,
    pub bones_per_vert: usize,
    pub indices: Vec<u32>,
    pub used_binds: Vec<usize>,
    pub blend_deltas: Vec<Vec<Vector3>>,
    pub blend_normal_deltas: Vec<Vec<Vector3>>,
}

impl SkinnedSurface {
    pub fn triangle_count(&self) -> usize {
        self.indices.len() / 3
    }
}

pub(crate) struct SkinnedMeshData {
    pub surfaces: Vec<SkinnedSurface>,
    pub flat_tri_indices: Vec<u32>,
    pub total_verts: usize,
}

#[derive(Clone)]
pub(crate) struct PosedMesh {
    pub faces: PackedVector3Array,
    pub packed_normals: Vec<u32>,
    pub pose_hash: u64,
}

impl SkinnedMeshData {
    pub fn extract(mesh: &Gd<Mesh>) -> Self {
        let surface_count = mesh.get_surface_count();
        let array_mesh = mesh.clone().try_cast::<ArrayMesh>().ok();
        let is_relative_blend = array_mesh
            .as_ref()
            .is_some_and(|am| am.get_blend_shape_mode() == BlendShapeMode::RELATIVE);
        let mut surfaces = Vec::with_capacity(surface_count.max(0) as usize);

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
            let b_slot = ArrayType::BONES.ord() as usize;
            let w_slot = ArrayType::WEIGHTS.ord() as usize;
            if arrays.len() <= w_slot.max(b_slot).max(v_slot) {
                continue;
            }
            let Ok(verts_arr) = arrays.at(v_slot).try_to::<PackedVector3Array>() else {
                continue;
            };
            let rest_verts = verts_arr.as_slice();
            if rest_verts.len() < 3 {
                continue;
            }
            let Ok(bones_arr) = arrays.at(b_slot).try_to::<PackedInt32Array>() else {
                continue;
            };
            let Ok(weights_arr) = arrays.at(w_slot).try_to::<PackedFloat32Array>() else {
                continue;
            };
            let vert_count = rest_verts.len();
            let bones_slice = bones_arr.as_slice();
            let weights_slice = weights_arr.as_slice();
            if bones_slice.len() != weights_slice.len() || bones_slice.is_empty() {
                continue;
            }
            if bones_slice.len() % vert_count != 0 {
                continue;
            }
            let bones_per_vert = bones_slice.len() / vert_count;
            if bones_per_vert != 4 && bones_per_vert != 8 {
                continue;
            }

            let mut bones = Vec::with_capacity(bones_slice.len());
            let mut weights = Vec::with_capacity(weights_slice.len());
            let mut used_flags: Vec<bool> = Vec::new();
            for (&b, &w) in bones_slice.iter().zip(weights_slice.iter()) {
                let clean_w = if w.is_finite() && w > 0.0 { w } else { 0.0 };
                let clean_b = if b >= 0 && b <= u16::MAX as i32 {
                    b as u16
                } else {
                    0
                };
                if clean_w > 0.0 {
                    let bi = clean_b as usize;
                    if bi >= used_flags.len() {
                        used_flags.resize(bi + 1, false);
                    }
                    used_flags[bi] = true;
                }
                bones.push(clean_b);
                weights.push(clean_w);
            }
            let used_binds: Vec<usize> = used_flags
                .iter()
                .enumerate()
                .filter_map(|(idx, &used)| used.then_some(idx))
                .collect();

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
                    && rest_verts[i0].is_finite()
                    && rest_verts[i1].is_finite()
                    && rest_verts[i2].is_finite()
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
                            push_tri(
                                &mut indices,
                                tri[0] as usize,
                                tri[1] as usize,
                                tri[2] as usize,
                            );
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

            // Extract smooth vertex normals (or synthesize from rest triangles if absent).
            let n_slot = ArrayType::NORMAL.ord() as usize;
            let rest_normals = if arrays.len() > n_slot {
                if let Ok(nrm_arr) = arrays.at(n_slot).try_to::<PackedVector3Array>() {
                    let ns = nrm_arr.as_slice();
                    if ns.len() == vert_count {
                        ns.iter()
                            .map(|n| {
                                let l2 = n.length_squared();
                                if l2 > 1e-12 && n.is_finite() {
                                    *n / l2.sqrt()
                                } else {
                                    Vector3::UP
                                }
                            })
                            .collect()
                    } else {
                        compute_smooth_normals(rest_verts, &indices)
                    }
                } else {
                    compute_smooth_normals(rest_verts, &indices)
                }
            } else {
                compute_smooth_normals(rest_verts, &indices)
            };

            // Extract primary UVs for per-vertex texture sampling.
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

            // Blend shape vertex & normal deltas:
            // - BLEND_SHAPE_MODE_RELATIVE stores vertex offsets directly (base + sum(w * shape)).
            // - BLEND_SHAPE_MODE_NORMALIZED stores target positions (base + sum(w * (shape - base))).
            let mut blend_deltas = Vec::new();
            let mut blend_normal_deltas = Vec::new();
            let bs_arrays = mesh.surface_get_blend_shape_arrays(s);
            for bs_i in 0..bs_arrays.len() {
                let bs_arr = bs_arrays.at(bs_i);
                let mut pos_delta = Vec::new();
                if bs_arr.len() > v_slot {
                    if let Ok(bs_verts) = bs_arr.at(v_slot).try_to::<PackedVector3Array>() {
                        let bvs = bs_verts.as_slice();
                        if bvs.len() == vert_count {
                            pos_delta.reserve(vert_count);
                            for (bv, rv) in bvs.iter().zip(rest_verts.iter()) {
                                let d = if is_relative_blend { *bv } else { *bv - *rv };
                                pos_delta.push(if d.is_finite() { d } else { Vector3::ZERO });
                            }
                        }
                    }
                }
                blend_deltas.push(pos_delta);

                let mut nrm_delta = Vec::new();
                if bs_arr.len() > n_slot {
                    if let Ok(bs_nrms) = bs_arr.at(n_slot).try_to::<PackedVector3Array>() {
                        let bns = bs_nrms.as_slice();
                        if bns.len() == vert_count {
                            nrm_delta.reserve(vert_count);
                            for (bn, rn) in bns.iter().zip(rest_normals.iter()) {
                                let d = if is_relative_blend { *bn } else { *bn - *rn };
                                nrm_delta.push(if d.is_finite() { d } else { Vector3::ZERO });
                            }
                        }
                    }
                }
                blend_normal_deltas.push(nrm_delta);
            }

            surfaces.push(SkinnedSurface {
                surface_index: s,
                rest_verts: rest_verts.to_vec(),
                rest_normals,
                uvs,
                bones,
                weights,
                bones_per_vert,
                indices,
                used_binds,
                blend_deltas,
                blend_normal_deltas,
            });
        }

        let mut total_verts = 0usize;
        let mut flat_tri_indices = Vec::new();
        for surf in &surfaces {
            let base = total_verts as u32;
            flat_tri_indices.reserve(surf.indices.len());
            for &idx in &surf.indices {
                flat_tri_indices.push(base + idx);
            }
            total_verts += surf.rest_verts.len();
        }

        Self {
            surfaces,
            flat_tri_indices,
            total_verts,
        }
    }
}

#[derive(Default)]
struct CapturedSkeletonPose {
    poses: Vec<Transform3D>,
    bone_count: i32,
}

/// Observes a modified Skeleton3D without extending its lifetime (stores only InstanceId).
/// Captures final modified global poses during `skeleton_updated` — the exact same moment
/// `BoneAttachment3D` syncs equipment — before `Skeleton3D` restores pre-modifier poses.
struct SkeletonWatcher {
    skeleton_id: InstanceId,
    updated_cb: Callable,
    bone_list_cb: Callable,
    captured: Rc<RefCell<CapturedSkeletonPose>>,
    captured_valid: Rc<Cell<bool>>,
    last_used: u64,
    seen: bool,
}

impl SkeletonWatcher {
    fn new(skeleton: &Gd<Skeleton3D>, tick: u64) -> Self {
        let skeleton_id = skeleton.instance_id();
        let captured = Rc::new(RefCell::new(CapturedSkeletonPose::default()));
        let captured_valid = Rc::new(Cell::new(false));

        let valid_bl = captured_valid.clone();
        let bone_list_cb = Callable::from_fn("rt_skeleton_bone_list_changed", move |_| {
            valid_bl.set(false);
        });
        Signal::from_object_signal(skeleton, "bone_list_changed").connect(&bone_list_cb);

        let skel_id = skeleton_id;
        let cap = captured.clone();
        let valid_upd = captured_valid.clone();
        let updated_cb = Callable::from_fn("rt_skeleton_updated_capture", move |_| {
            let Ok(skel) = Gd::<Skeleton3D>::try_from_instance_id(skel_id) else {
                valid_upd.set(false);
                return;
            };
            if !skel.is_inside_tree() || !skel.is_visible_in_tree() {
                valid_upd.set(false);
                return;
            }
            // Read all bone global poses BEFORE borrowing RefCell so any re-entrant
            // signal emitted by Skeleton3D can never cause a double borrow panic.
            let bone_count = skel.get_bone_count().max(0);
            let mut poses = Vec::with_capacity(bone_count as usize);
            for b in 0..bone_count {
                poses.push(skel.get_bone_global_pose(b));
            }
            if let Ok(mut state) = cap.try_borrow_mut() {
                state.poses = poses;
                state.bone_count = bone_count;
                valid_upd.set(true);
            }
        });
        Signal::from_object_signal(skeleton, "skeleton_updated").connect(&updated_cb);

        Self {
            skeleton_id,
            updated_cb,
            bone_list_cb,
            captured,
            captured_valid,
            last_used: tick,
            seen: true,
        }
    }

    fn is_alive_and_visible(&self) -> bool {
        Gd::<Skeleton3D>::try_from_instance_id(self.skeleton_id)
            .is_ok_and(|skel| skel.is_inside_tree() && skel.is_visible_in_tree())
    }
}

impl Drop for SkeletonWatcher {
    fn drop(&mut self) {
        if let Ok(skel) = Gd::<Skeleton3D>::try_from_instance_id(self.skeleton_id) {
            let sig = Signal::from_object_signal(&skel, "skeleton_updated");
            if sig.is_connected(&self.updated_cb) {
                sig.disconnect(&self.updated_cb);
            }
            let bl_sig = Signal::from_object_signal(&skel, "bone_list_changed");
            if bl_sig.is_connected(&self.bone_list_cb) {
                bl_sig.disconnect(&self.bone_list_cb);
            }
        }
    }
}

/// Inspects direct children of `Skeleton3D` for `SkeletonModifier3D` nodes.
/// Returns `(has_any_modifier, has_active_modifier)`.
fn inspect_skeleton_modifiers(skeleton: &Skeleton3D) -> (bool, bool) {
    let mut has_any = false;
    let mut has_active = false;
    let count = skeleton.get_child_count();
    for i in 0..count {
        let Some(child) = skeleton.get_child(i) else {
            continue;
        };
        if let Ok(modifier) = child.try_cast::<SkeletonModifier3D>() {
            has_any = true;
            if modifier.is_active() && modifier.get_influence() > 0.0 {
                has_active = true;
                break;
            }
        }
    }
    (has_any, has_active)
}

fn collect_bind_entries(
    skin: &Skin,
    skeleton: &Skeleton3D,
) -> (i32, i32, Vec<i32>, Vec<Transform3D>) {
    let bind_count = skin.get_bind_count().max(0);
    let bone_count = skeleton.get_bone_count().max(0);
    let mut bind_to_bone = Vec::with_capacity(bind_count as usize);
    let mut bind_poses = Vec::with_capacity(bind_count as usize);
    for b in 0..bind_count {
        let name = skin.get_bind_name(b);
        let bone_idx = if !name.is_empty() {
            skeleton.find_bone(&name.to_string())
        } else {
            skin.get_bind_bone(b)
        };
        bind_to_bone.push(if bone_idx >= 0 && bone_idx < bone_count {
            bone_idx
        } else {
            -1
        });
        bind_poses.push(skin.get_bind_pose(b));
    }
    (bind_count, bone_count, bind_to_bone, bind_poses)
}

pub(crate) struct SkinBindMap {
    skin_id: InstanceId,
    skeleton_id: InstanceId,
    dirty: Rc<Cell<bool>>,
    skin_cb: Callable,
    bone_list_cb: Callable,
    bind_count: i32,
    bone_count: i32,
    revision: u64,
    bind_to_bone: Vec<i32>,
    bind_poses: Vec<Transform3D>,
    last_used: u64,
}

impl SkinBindMap {
    fn new(skin: &Gd<Skin>, skeleton: &Gd<Skeleton3D>, revision: u64, tick: u64) -> Self {
        let (bind_count, bone_count, bind_to_bone, bind_poses) =
            collect_bind_entries(skin, skeleton);
        let skin_id = skin.instance_id();
        let skeleton_id = skeleton.instance_id();
        let dirty = Rc::new(Cell::new(false));

        let flag_skin = dirty.clone();
        let skin_cb = Callable::from_fn("rt_skin_changed", move |_| flag_skin.set(true));
        Signal::from_object_signal(skin, "changed").connect(&skin_cb);

        let flag_skel = dirty.clone();
        let bone_list_cb = Callable::from_fn("rt_bind_bone_list_changed", move |_| {
            flag_skel.set(true);
        });
        Signal::from_object_signal(skeleton, "bone_list_changed").connect(&bone_list_cb);

        Self {
            skin_id,
            skeleton_id,
            dirty,
            skin_cb,
            bone_list_cb,
            bind_count,
            bone_count,
            revision,
            bind_to_bone,
            bind_poses,
            last_used: tick,
        }
    }

    fn needs_check(&self, skin: &Skin, skeleton: &Skeleton3D) -> bool {
        self.dirty.get()
            || self.bind_count != skin.get_bind_count().max(0)
            || self.bone_count != skeleton.get_bone_count().max(0)
    }

    /// Re-reads skin binds and skeleton bone indices when signaled dirty.
    /// Returns `true` only if the resolved mapping or bind poses actually changed,
    /// avoiding spurious invalidations from Godot's initial lazy bone-list flush.
    fn sync_if_changed(&mut self, skin: &Skin, skeleton: &Skeleton3D, next_revision: u64) -> bool {
        self.dirty.set(false);
        let (bind_count, bone_count, bind_to_bone, bind_poses) =
            collect_bind_entries(skin, skeleton);
        let changed = self.bind_count != bind_count
            || self.bone_count != bone_count
            || self.bind_to_bone != bind_to_bone
            || self.bind_poses != bind_poses;
        if changed {
            self.bind_count = bind_count;
            self.bone_count = bone_count;
            self.bind_to_bone = bind_to_bone;
            self.bind_poses = bind_poses;
            self.revision = next_revision;
        }
        changed
    }

    fn is_alive(&self) -> bool {
        Gd::<Skin>::try_from_instance_id(self.skin_id).is_ok()
            && Gd::<Skeleton3D>::try_from_instance_id(self.skeleton_id).is_ok()
    }
}

impl Drop for SkinBindMap {
    fn drop(&mut self) {
        if let Ok(skin) = Gd::<Skin>::try_from_instance_id(self.skin_id) {
            let sig = Signal::from_object_signal(&skin, "changed");
            if sig.is_connected(&self.skin_cb) {
                sig.disconnect(&self.skin_cb);
            }
        }
        if let Ok(skel) = Gd::<Skeleton3D>::try_from_instance_id(self.skeleton_id) {
            let sig = Signal::from_object_signal(&skel, "bone_list_changed");
            if sig.is_connected(&self.bone_list_cb) {
                sig.disconnect(&self.bone_list_cb);
            }
        }
    }
}

pub(crate) struct SkinnedNodeCache {
    node_id: InstanceId,
    mesh_id: i64,
    mesh_revision: u64,
    skin_id: i64,
    bind_revision: u64,
    skeleton_id: i64,
    pose_hash: u64,
    faces: PackedVector3Array,
    packed_normals: Vec<u32>,
    last_used: u64,
}

#[derive(Default)]
pub(crate) struct SkinningState {
    bind_maps: HashMap<(i64, i64), SkinBindMap>,
    nodes: HashMap<i64, SkinnedNodeCache>,
    watchers: HashMap<i64, SkeletonWatcher>,
    scratch_verts: Vec<Vector3>,
    scratch_faces: Vec<Vector3>,
    use_tick: u64,
    next_bind_revision: u64,
    pub bind_rebuilds: i64,
    pub pose_rebuilds: i64,
    pub pose_cache_hits: i64,
}

fn hash_f32(hash: &mut u64, v: f32) {
    // Quantize to ~0.1 mm / 1e-4 to ignore tiny sub-pixel float jitter while
    // catching every visible animation step.
    let q = (v * 10000.0).round() as i64 as u64;
    *hash ^= q;
    *hash = hash.wrapping_mul(0x100000001b3);
}

fn hash_transform(hash: &mut u64, xf: &Transform3D) {
    for c in [
        xf.basis.col_a(),
        xf.basis.col_b(),
        xf.basis.col_c(),
        xf.origin,
    ] {
        hash_f32(hash, c.x);
        hash_f32(hash, c.y);
        hash_f32(hash, c.z);
    }
}

impl SkinningState {
    pub fn clear(&mut self) {
        self.bind_maps.clear();
        self.nodes.clear();
        self.watchers.clear();
        self.bind_rebuilds = 0;
        self.pose_rebuilds = 0;
        self.pose_cache_hits = 0;
    }

    /// Removes watchers for freed/hidden/unseen modified skeletons and purges dead cache entries.
    /// Live unseen bind maps and node caches remain bounded by LRU to prevent crowd churn.
    pub fn cleanup_after_frame(&mut self) {
        self.watchers
            .retain(|_, w| std::mem::take(&mut w.seen) && w.is_alive_and_visible());
        self.bind_maps.retain(|_, m| m.is_alive());
        self.nodes
            .retain(|_, n| Gd::<MeshInstance3D>::try_from_instance_id(n.node_id).is_ok());
    }

    fn next_tick(&mut self) -> u64 {
        self.use_tick = self.use_tick.wrapping_add(1);
        self.use_tick
    }

    fn evict_bind_map_if_full(&mut self) {
        if self.bind_maps.len() < MAX_BIND_MAP_CACHE {
            return;
        }
        self.bind_maps.retain(|_, m| m.is_alive());
        if self.bind_maps.len() >= MAX_BIND_MAP_CACHE {
            if let Some(oldest_key) = self
                .bind_maps
                .iter()
                .min_by_key(|(_, m)| m.last_used)
                .map(|(k, _)| *k)
            {
                self.bind_maps.remove(&oldest_key);
            }
        }
    }

    fn evict_node_cache_if_full(&mut self) {
        if self.nodes.len() < MAX_SKINNED_NODE_CACHE {
            return;
        }
        self.nodes
            .retain(|_, n| Gd::<MeshInstance3D>::try_from_instance_id(n.node_id).is_ok());
        if self.nodes.len() >= MAX_SKINNED_NODE_CACHE {
            if let Some(oldest_key) = self
                .nodes
                .iter()
                .min_by_key(|(_, n)| n.last_used)
                .map(|(k, _)| *k)
            {
                self.nodes.remove(&oldest_key);
            }
        }
    }

    fn evict_watcher_if_full(&mut self) {
        if self.watchers.len() < MAX_SKELETON_WATCHERS {
            return;
        }
        self.watchers.retain(|_, w| w.is_alive_and_visible());
        if self.watchers.len() >= MAX_SKELETON_WATCHERS {
            if let Some(oldest_key) = self
                .watchers
                .iter()
                .min_by_key(|(_, w)| w.last_used)
                .map(|(k, _)| *k)
            {
                self.watchers.remove(&oldest_key);
            }
        }
    }

    /// Skins all surfaces of `mesh_data` for `instance` using `skin` and `skeleton`.
    /// For modified skeletons (`SkeletonModifier3D`), consumes the final global bone poses
    /// captured during `skeleton_updated` (matching `BoneAttachment3D` equipment) until
    /// the next update or invalidation. Reuses the cached `PackedVector3Array` when poses, mesh revision,
    /// bind revision, and blend weights are unchanged.
    #[allow(clippy::too_many_arguments)]
    pub fn pose_mesh(
        &mut self,
        instance: &Gd<MeshInstance3D>,
        mesh_id: i64,
        mesh_revision: u64,
        mesh_data: &SkinnedMeshData,
        skin: &Gd<Skin>,
        skeleton: &Gd<Skeleton3D>,
        bone_pose_cache: &mut HashMap<(i64, i32), Transform3D>,
    ) -> Option<PosedMesh> {
        if mesh_data.surfaces.is_empty() {
            return None;
        }
        if !skeleton.is_inside_tree() || !skeleton.is_visible_in_tree() {
            return None;
        }

        let tick = self.next_tick();
        let node_inst_id = instance.instance_id();
        let node_id = node_inst_id.to_i64();
        let skin_id = skin.instance_id().to_i64();
        let skeleton_id = skeleton.instance_id().to_i64();

        let (has_any_modifier, has_active_modifier) = inspect_skeleton_modifiers(skeleton);

        // Maintain a `skeleton_updated` watcher only for skeletons that have SkeletonModifier3D
        // children; disconnect immediately if modifiers are removed.
        let captured_handle = if has_any_modifier {
            if !self.watchers.contains_key(&skeleton_id) {
                self.evict_watcher_if_full();
                self.watchers
                    .insert(skeleton_id, SkeletonWatcher::new(skeleton, tick));
            }
            let watcher = self.watchers.get_mut(&skeleton_id)?;
            watcher.last_used = tick;
            watcher.seen = true;
            Some((watcher.captured.clone(), watcher.captured_valid.clone()))
        } else {
            self.watchers.remove(&skeleton_id);
            None
        };

        let map_key = (skin_id, skeleton_id);
        if !self.bind_maps.contains_key(&map_key) {
            self.evict_bind_map_if_full();
            self.next_bind_revision = self.next_bind_revision.wrapping_add(1);
            let rev = self.next_bind_revision;
            self.bind_maps
                .insert(map_key, SkinBindMap::new(skin, skeleton, rev, tick));
            self.bind_rebuilds += 1;
        } else if self
            .bind_maps
            .get(&map_key)
            .is_some_and(|m| m.needs_check(skin, skeleton))
        {
            let candidate_rev = self.next_bind_revision.wrapping_add(1);
            if let Some(m) = self.bind_maps.get_mut(&map_key) {
                if m.sync_if_changed(skin, skeleton, candidate_rev) {
                    self.next_bind_revision = candidate_rev;
                    self.bind_rebuilds += 1;
                }
            }
        }

        let bind_map = self.bind_maps.get_mut(&map_key)?;
        bind_map.last_used = tick;
        let bind_revision = bind_map.revision;

        // Collect active blend shape weights once for this MeshInstance3D.
        let bs_count = instance.get_blend_shape_count().max(0) as usize;
        let mut active_blends: Vec<(usize, f32)> = Vec::new();
        for bi in 0..bs_count {
            let w = instance.get_blend_shape_value(bi as i32);
            if w.is_finite() && w.abs() > 1e-4 {
                active_blends.push((bi, w));
            }
        }

        // Manual NPCs and hit-stop hold their last skinned pose indefinitely.
        // Keep the same pose as attached equipment until the next skeleton update.
        // Pre-populate `bone_pose_cache` from the captured slice with ZERO Godot FFI calls
        // while borrowing `RefCell`. Otherwise fall back to `get_bone_global_pose`.
        if has_active_modifier {
            if let Some((ref captured_rc, ref captured_valid)) = captured_handle {
                if captured_valid.get() {
                    let skel_bone_count = skeleton.get_bone_count().max(0);
                    let cap = captured_rc.borrow();
                    if cap.bone_count == skel_bone_count {
                        for surf in &mesh_data.surfaces {
                            for &b in &surf.used_binds {
                                if let Some(&bone_idx) = bind_map.bind_to_bone.get(b) {
                                    if bone_idx >= 0 {
                                        if let Some(&pose) = cap.poses.get(bone_idx as usize) {
                                            bone_pose_cache
                                                .entry((skeleton_id, bone_idx))
                                                .or_insert(pose);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // Build per-bind skinning matrices only for binds referenced by this mesh's surfaces.
        let bind_count = bind_map.bind_to_bone.len();
        let mut skin_mats: Vec<Option<Transform3D>> = vec![None; bind_count];
        let mut pose_hash: u64 = 0xcbf29ce484222325;
        for &(bi, w) in &active_blends {
            pose_hash ^= bi as u64;
            pose_hash = pose_hash.wrapping_mul(0x100000001b3);
            hash_f32(&mut pose_hash, w);
        }

        for surf in &mesh_data.surfaces {
            for &b in &surf.used_binds {
                if b >= bind_count {
                    continue;
                }
                if skin_mats[b].is_some() {
                    continue;
                }
                let bone_idx = bind_map.bind_to_bone[b];
                let mat = if bone_idx >= 0 {
                    let gpose = *bone_pose_cache
                        .entry((skeleton_id, bone_idx))
                        .or_insert_with(|| skeleton.get_bone_global_pose(bone_idx));
                    let combined = gpose * bind_map.bind_poses[b];
                    if combined.is_finite() {
                        combined
                    } else {
                        Transform3D::IDENTITY
                    }
                } else {
                    Transform3D::IDENTITY
                };
                hash_transform(&mut pose_hash, &mat);
                skin_mats[b] = Some(mat);
            }
        }

        if let Some(cached) = self.nodes.get_mut(&node_id) {
            cached.last_used = tick;
            if cached.mesh_id == mesh_id
                && cached.mesh_revision == mesh_revision
                && cached.skin_id == skin_id
                && cached.bind_revision == bind_revision
                && cached.skeleton_id == skeleton_id
                && cached.pose_hash == pose_hash
            {
                self.pose_cache_hits += 1;
                return Some(PosedMesh {
                    faces: cached.faces.clone(),
                    packed_normals: cached.packed_normals.clone(),
                    pose_hash,
                });
            }
        }

        let total_idx: usize = mesh_data.surfaces.iter().map(|s| s.indices.len()).sum();
        if total_idx == 0 {
            return None;
        }
        self.scratch_faces.clear();
        self.scratch_faces.reserve(total_idx);
        let mut packed_normals = Vec::with_capacity(mesh_data.total_verts);

        for surf in &mesh_data.surfaces {
            let vcount = surf.rest_verts.len();
            self.scratch_verts.clear();
            self.scratch_verts.resize(vcount, Vector3::ZERO);
            let bpv = surf.bones_per_vert;

            for v in 0..vcount {
                let mut p = surf.rest_verts[v];
                let mut n = surf.rest_normals[v];
                for &(bi, bw) in &active_blends {
                    if let Some(deltas) = surf.blend_deltas.get(bi) {
                        if let Some(&d) = deltas.get(v) {
                            p += d * bw;
                        }
                    }
                    if let Some(ndeltas) = surf.blend_normal_deltas.get(bi) {
                        if let Some(&nd) = ndeltas.get(v) {
                            n += nd * bw;
                        }
                    }
                }
                let base = v * bpv;
                let mut acc = Vector3::ZERO;
                let mut n_acc = Vector3::ZERO;
                let mut wsum = 0.0_f32;
                for k in 0..bpv {
                    let w = surf.weights[base + k];
                    if w <= 0.0 {
                        continue;
                    }
                    let b = surf.bones[base + k] as usize;
                    if let Some(Some(mat)) = skin_mats.get(b) {
                        acc += (*mat * p) * w;
                        n_acc += (mat.basis * n) * w;
                        wsum += w;
                    }
                }
                let posed = if wsum > 1e-5 {
                    if (wsum - 1.0).abs() > 1e-3 {
                        acc / wsum
                    } else {
                        acc
                    }
                } else {
                    p
                };
                self.scratch_verts[v] = if posed.is_finite() { posed } else { p };
                let posed_n = if wsum > 1e-5 && n_acc.length_squared() > 1e-12 && n_acc.is_finite() {
                    n_acc
                } else {
                    n
                };
                packed_normals.push(oct_encode_snorm2x16(posed_n));
            }

            for tri in surf.indices.chunks_exact(3) {
                let a = self.scratch_verts[tri[0] as usize];
                let b = self.scratch_verts[tri[1] as usize];
                let c = self.scratch_verts[tri[2] as usize];
                if a.is_finite() && b.is_finite() && c.is_finite() {
                    self.scratch_faces.push(a);
                    self.scratch_faces.push(b);
                    self.scratch_faces.push(c);
                }
            }
        }

        if self.scratch_faces.is_empty() {
            return None;
        }
        let faces = PackedVector3Array::from(self.scratch_faces.as_slice());
        if !self.nodes.contains_key(&node_id) {
            self.evict_node_cache_if_full();
        }
        self.nodes.insert(
            node_id,
            SkinnedNodeCache {
                node_id: node_inst_id,
                mesh_id,
                mesh_revision,
                skin_id,
                bind_revision,
                skeleton_id,
                pose_hash,
                faces: faces.clone(),
                packed_normals: packed_normals.clone(),
                last_used: tick,
            },
        );
        self.pose_rebuilds += 1;
        Some(PosedMesh {
            faces,
            packed_normals,
            pose_hash,
        })
    }
}
