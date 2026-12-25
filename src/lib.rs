mod query;
use godot::classes::{
    BaseMaterial3D, Mesh, MeshInstance3D,
    base_material_3d::{BlendMode, DistanceFadeMode, Feature, Flags, ShadingMode, Transparency},
};
use godot::prelude::*;
use std::{cell::Cell, collections::HashMap, rc::Rc};

const REFLECTION_COLOR_META: &str = "rt_reflection_color";

struct HardwareRt;
#[gdextension]
unsafe impl ExtensionLibrary for HardwareRt {}

// Mesh resources may be shared by many nodes. Only re-extract triangles after
// Resource.changed, and disconnect the listener when the last instance leaves.
struct Snapshot {
    mesh: Gd<Mesh>,
    dirty: Rc<Cell<bool>>,
    callback: Callable,
    faces: PackedVector3Array,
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
            seen: false,
        }
    }

    fn read(&mut self) -> PackedVector3Array {
        self.seen = true;
        if self.dirty.replace(false) {
            self.faces = self.mesh.get_faces();
            if self.faces.as_slice().iter().any(|p| !p.is_finite()) {
                self.faces = self
                    .faces
                    .as_slice()
                    .chunks_exact(3)
                    .filter(|tri| tri.iter().all(|p| p.is_finite()))
                    .flatten()
                    .copied()
                    .collect();
            }
        }
        self.faces.clone()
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

type Instance = (i64, Transform3D, PackedVector3Array);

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

// Main thread only. Evaluates a single linear fallback radiance + validity flag
// for an accepted MeshInstance3D without retaining any scene objects.
fn reflection_material(
    instance: &MeshInstance3D,
    mesh: &Mesh,
    meta_key: &StringName,
    ambient: f32,
) -> [f32; 4] {
    if instance.has_meta(meta_key) {
        if let Ok(color) = instance.get_meta(meta_key).try_to::<Color>() {
            return match finite_nonneg_rgb(color) {
                Some([r, g, b]) => [r, g, b, 1.0],
                None => [0.0; 4],
            };
        }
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
    let Ok(base) = material.try_cast::<BaseMaterial3D>() else {
        return [0.0; 4];
    };
    if !is_opaque_base_material(&base) {
        return [0.0; 4];
    }
    let Some([ar, ag, ab]) = srgb_to_linear_rgb(base.get_albedo()) else {
        return [0.0; 4];
    };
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
            let Some([er, eg, eb]) = srgb_to_linear_rgb(base.get_emission()) else {
                return [0.0; 4];
            };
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

/// Immutable geometry handoff. No live scene nodes cross the thread boundary.
#[derive(GodotClass)]
#[class(base=RefCounted, no_init)]
struct RtFrame {
    base: Base<RefCounted>,
    instances: Vec<Instance>,
    reflection_materials: PackedFloat32Array,
}

#[godot_api]
impl RtFrame {
    #[func]
    fn reflection_materials(&self) -> PackedFloat32Array {
        self.reflection_materials.clone()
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
    cache: query::Cache,
}

impl RtGeometry {
    fn collect_instances(
        &mut self,
        root: Gd<Node>,
        mut reflection_materials: Option<&mut Vec<f32>>,
        ambient: f32,
    ) -> Vec<Instance> {
        let meta_key = reflection_materials
            .as_ref()
            .map(|_| StringName::from(REFLECTION_COLOR_META));
        let mut instances = Vec::new();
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
            let id = mesh.instance_id().to_i64();
            let entry = self.meshes.entry(id).or_insert_with(|| Snapshot::new(mesh));
            let faces = entry.read();
            if !faces.is_empty() {
                if let (Some(materials), Some(meta_key)) =
                    (reflection_materials.as_deref_mut(), meta_key.as_ref())
                {
                    materials.extend_from_slice(&reflection_material(
                        &instance,
                        &entry.mesh,
                        meta_key,
                        ambient,
                    ));
                }
                instances.push((id, world, faces));
            }
        }
        self.meshes
            .retain(|_, entry| std::mem::take(&mut entry.seen));
        instances
    }

    fn instances(&mut self, root: Gd<Node>) -> Vec<Instance> {
        self.collect_instances(root, None, 0.0)
    }
}

#[godot_api]
impl RtGeometry {
    #[func]
    fn snapshot(&mut self, root: Gd<Node>) -> Gd<RtFrame> {
        let instances = self.instances(root);
        Gd::from_init_fn(|base| RtFrame {
            base,
            instances,
            reflection_materials: PackedFloat32Array::new(),
        })
    }

    #[func]
    fn snapshot_with_materials(&mut self, root: Gd<Node>, ambient: f32) -> Gd<RtFrame> {
        let mut materials = Vec::new();
        let instances = self.collect_instances(root, Some(&mut materials), ambient.clamp(0.0, 1.0));
        let reflection_materials = PackedFloat32Array::from(materials.as_slice());
        Gd::from_init_fn(|base| RtFrame {
            base,
            instances,
            reflection_materials,
        })
    }

    #[func]
    fn collect_faces(&mut self, root: Gd<Node>) -> PackedVector3Array {
        let mut vertices = Vec::new();
        for (_, world, faces) in self.instances(root) {
            vertices.extend(faces.as_slice().iter().map(|p| world * *p));
        }
        PackedVector3Array::from(vertices.as_slice())
    }

    #[func]
    fn is_supported(&self) -> bool {
        query::supported()
    }

    #[func]
    fn cache_stats(&self) -> PackedInt64Array {
        PackedInt64Array::from(&self.cache.stats())
    }

    #[func]
    fn clear_cache(&mut self) {
        self.meshes.clear();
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
