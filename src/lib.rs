mod query;
use godot::classes::MeshInstance3D;
use godot::prelude::*;

struct HardwareRt;
#[gdextension]
unsafe impl ExtensionLibrary for HardwareRt {}

/// Static triangle snapshot. Only access the scene tree on the main thread.
#[derive(GodotClass)]
#[class(base=RefCounted, init)]
struct RtGeometry {
    base: Base<RefCounted>,
}

#[godot_api]
impl RtGeometry {
    #[func]
    fn collect_faces(&self, root: Gd<Node>) -> PackedVector3Array {
        let mut vertices = Vec::new();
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
            let faces = mesh.get_faces();
            for triangle in faces.as_slice().chunks_exact(3) {
                let points = [triangle[0], triangle[1], triangle[2]].map(|p| world * p);
                if points.iter().all(|p| p.is_finite()) {
                    vertices.extend(points);
                }
            }
        }
        PackedVector3Array::from(vertices.as_slice())
    }

    #[func]
    fn is_supported(&self) -> bool {
        query::supported()
    }

    #[func]
    fn trace_depth(
        &self,
        root: Gd<Node>,
        origin: Vector3,
        span: f32,
        size: u32,
    ) -> PackedFloat32Array {
        match query::trace(self.collect_faces(root), origin, span, size) {
            Ok(depth) => depth,
            Err(message) => {
                godot_warn!("{message}");
                PackedFloat32Array::new()
            }
        }
    }
}
