mod query;
use godot::classes::{Mesh, MeshInstance3D};
use godot::prelude::*;
use std::{cell::Cell, collections::HashMap, rc::Rc};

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

/// Immutable geometry handoff. No live scene nodes cross the thread boundary.
#[derive(GodotClass)]
#[class(base=RefCounted, no_init)]
struct RtFrame {
    base: Base<RefCounted>,
    instances: Vec<Instance>,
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
    fn instances(&mut self, root: Gd<Node>) -> Vec<(i64, Transform3D, PackedVector3Array)> {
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
            let faces = self
                .meshes
                .entry(id)
                .or_insert_with(|| Snapshot::new(mesh))
                .read();
            if !faces.is_empty() {
                instances.push((id, world, faces));
            }
        }
        self.meshes
            .retain(|_, entry| std::mem::take(&mut entry.seen));
        instances
    }
}

#[godot_api]
impl RtGeometry {
    #[func]
    fn snapshot(&mut self, root: Gd<Node>) -> Gd<RtFrame> {
        let instances = self.instances(root);
        Gd::from_init_fn(|base| RtFrame { base, instances })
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
