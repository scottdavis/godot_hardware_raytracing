use std::collections::{HashMap, HashSet};

use godot::classes::{
    RdAccelerationStructureGeometry, RdAccelerationStructureInstance, RdShaderSource, RdUniform,
    RenderingDevice, RenderingServer, rendering_device::*,
};
use godot::prelude::*;

pub fn supported() -> bool {
    RenderingServer::singleton()
        .get_rendering_device()
        .is_some_and(|rd| rd.has_feature(Features::RAY_QUERY))
}

struct BlasEntry {
    blas: Rid,
    vertex_buffer: Rid,
    faces: PackedVector3Array,
    version: u64,
    dynamic: bool,
    vertex_count: u32,
}

#[derive(Clone, Copy, PartialEq)]
struct InstanceKey {
    blas_version: u64,
    transform: Transform3D,
    transmissive: bool,
    reflection_only: bool,
}

struct GpuState {
    rd: Option<Gd<RenderingDevice>>,
    owns_device: bool,
    shader: Rid,
    pipeline: Rid,
    blases: HashMap<crate::BlasKey, BlasEntry>,
    next_blas_version: u64,
    tlas: Option<Rid>,
    tlas_capacity: u32,
    last_scene: Vec<InstanceKey>,
    output: Option<Rid>,
    output_bytes: u32,
    uniform_set: Option<Rid>,
}

impl GpuState {
    fn new() -> Result<Self, String> {
        let mut rd = RenderingServer::singleton()
            .create_local_rendering_device()
            .ok_or("No local device")?;
        if !rd.has_feature(Features::RAY_QUERY) {
            rd.free();
            return Err("No local ray query support".into());
        }
        let mut source = RdShaderSource::new_gd();
        source.set_stage_source(ShaderStage::COMPUTE, include_str!("query.comp"));
        let Some(spirv) = rd.shader_compile_spirv_from_source(&source) else {
            rd.free();
            return Err("Shader compilation failed".into());
        };
        let error = spirv.get_stage_compile_error(ShaderStage::COMPUTE);
        if !error.is_empty() {
            rd.free();
            return Err(error.to_string());
        }
        let shader = rd.shader_create_from_spirv(&spirv);
        if !shader.is_valid() {
            rd.free();
            return Err("Shader creation failed".into());
        }
        let pipeline = rd.compute_pipeline_create(shader);
        if !pipeline.is_valid() {
            rd.free_rid(shader);
            rd.free();
            return Err("Compute pipeline creation failed".into());
        }
        Ok(Self::with_device(rd, shader, pipeline, true))
    }

    fn with_device(rd: Gd<RenderingDevice>, shader: Rid, pipeline: Rid, owns_device: bool) -> Self {
        Self {
            rd: Some(rd),
            owns_device,
            shader,
            pipeline,
            blases: HashMap::new(),
            next_blas_version: 1,
            tlas: None,
            tlas_capacity: 0,
            last_scene: Vec::new(),
            output: None,
            output_bytes: 0,
            uniform_set: None,
        }
    }

    fn rd_mut(&mut self) -> &mut Gd<RenderingDevice> {
        self.rd.as_mut().expect("RenderingDevice missing")
    }

    fn free_uniform_set(&mut self) {
        if let Some(set) = self.uniform_set.take() {
            let rd = self.rd_mut();
            if rd.uniform_set_is_valid(set) {
                rd.free_rid(set);
            }
        }
    }

    fn free_tlas(&mut self) {
        self.free_uniform_set();
        if let Some(tlas) = self.tlas.take() {
            self.rd_mut().free_rid(tlas);
        }
        self.tlas_capacity = 0;
        self.last_scene.clear();
    }

    fn free_retired_blases(&mut self, retired: &mut Vec<(Rid, Rid)>) {
        let rd = self.rd_mut();
        for (blas, vertex_buffer) in retired.drain(..) {
            rd.free_rid(blas);
            rd.free_rid(vertex_buffer);
        }
    }

    fn evict_all_blases(&mut self) {
        self.free_tlas();
        let rd = self.rd.as_mut().expect("RenderingDevice missing");
        for (_, entry) in self.blases.drain() {
            rd.free_rid(entry.blas);
            rd.free_rid(entry.vertex_buffer);
        }
    }

    fn evict_stale_blases(&mut self, active_ids: &HashSet<crate::BlasKey>) {
        let stale: Vec<crate::BlasKey> = self
            .blases
            .keys()
            .copied()
            .filter(|id| !active_ids.contains(id))
            .collect();
        let rd = self.rd.as_mut().expect("RenderingDevice missing");
        for id in stale {
            if let Some(entry) = self.blases.remove(&id) {
                rd.free_rid(entry.blas);
                rd.free_rid(entry.vertex_buffer);
            }
        }
    }
}

impl Drop for GpuState {
    fn drop(&mut self) {
        let Some(mut rd) = self.rd.take() else {
            return;
        };
        if !rd.is_instance_valid() {
            return;
        }
        if let Some(set) = self.uniform_set.take() {
            if rd.uniform_set_is_valid(set) {
                rd.free_rid(set);
            }
        }
        if let Some(output) = self.output.take() {
            rd.free_rid(output);
        }
        if let Some(tlas) = self.tlas.take() {
            rd.free_rid(tlas);
        }
        for (_, entry) in self.blases.drain() {
            rd.free_rid(entry.blas);
            rd.free_rid(entry.vertex_buffer);
        }
        if self.pipeline.is_valid() {
            rd.free_rid(self.pipeline);
        }
        if self.shader.is_valid() {
            rd.free_rid(self.shader);
        }
        if self.owns_device {
            rd.free();
        }
    }
}

fn build_blas(
    rd: &mut RenderingDevice,
    faces: &PackedVector3Array,
    dynamic: bool,
) -> Result<(Rid, Rid), String> {
    let bytes = faces.to_byte_array();
    let expected_bytes = faces
        .len()
        .checked_mul(12)
        .ok_or("Vertex buffer size overflow")?;
    if bytes.len() != expected_bytes || bytes.len() > u32::MAX as usize {
        return Err("Invalid triangles, origin, span or resolution".into());
    }
    let vertex_buffer = rd
        .vertex_buffer_create_ex(bytes.len() as u32)
        .data(&bytes)
        .creation_bits(
            BufferCreationBits::DEVICE_ADDRESS_BIT
                | BufferCreationBits::ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT,
        )
        .done();
    if !vertex_buffer.is_valid() {
        return Err("Vertex buffer allocation failed".into());
    }
    let mut geometry = RdAccelerationStructureGeometry::new_gd();
    geometry.set_vertex_buffer(vertex_buffer);
    geometry.set_vertex_stride(12);
    geometry.set_vertex_count(faces.len() as u32);
    geometry.set_vertex_format(DataFormat::R32G32B32_SFLOAT);
    geometry.set_flags(AccelerationStructureGeometryFlagBits::NO_DUPLICATE_ANY_HIT_INVOCATION_BIT);
    let flags = if dynamic {
        AccelerationStructureFlagBits::PREFER_FAST_BUILD_BIT
            | AccelerationStructureFlagBits::ALLOW_UPDATE_BIT
    } else {
        AccelerationStructureFlagBits::PREFER_FAST_TRACE_BIT
    };
    let blas = rd.blas_create(&array![&geometry], flags);
    if !blas.is_valid() {
        rd.free_rid(vertex_buffer);
        return Err("BLAS allocation failed".into());
    }
    if rd.blas_build(blas) != godot::global::Error::OK {
        rd.free_rid(blas);
        rd.free_rid(vertex_buffer);
        return Err("BLAS build failed".into());
    }
    Ok((blas, vertex_buffer))
}

fn update_blas_in_place(
    rd: &mut RenderingDevice,
    entry: &mut BlasEntry,
    faces: &PackedVector3Array,
) -> Result<(), String> {
    let bytes = faces.to_byte_array();
    let expected_bytes = faces
        .len()
        .checked_mul(12)
        .ok_or("Vertex buffer size overflow")?;
    if bytes.len() != expected_bytes || bytes.len() > u32::MAX as usize {
        return Err("Invalid dynamic triangle buffer".into());
    }
    if rd.buffer_update(entry.vertex_buffer, 0, bytes.len() as u32, &bytes)
        != godot::global::Error::OK
    {
        return Err("Dynamic vertex buffer update failed".into());
    }
    if rd.blas_build(entry.blas) != godot::global::Error::OK {
        return Err("Dynamic BLAS rebuild failed".into());
    }
    entry.faces = faces.clone();
    Ok(())
}

#[derive(Default)]
pub struct Cache {
    gpu: Option<GpuState>,
    stats: [i64; 4],
}

impl Cache {
    pub fn stats(&self) -> [i64; 4] {
        self.stats
    }

    pub fn trace(
        &mut self,
        meshes: Vec<crate::Instance>,
        origin: Vector3,
        span: f32,
        size: u32,
    ) -> Result<PackedFloat32Array, String> {
        if !(8..=4096).contains(&size)
            || !size.is_multiple_of(8)
            || !origin.is_finite()
            || !span.is_finite()
            || span <= 0.0
        {
            return Err("Invalid triangles, origin, span or resolution".into());
        }
        // Snapshot::read filters non-finite triangles before sharing its packed array.
        let active = meshes;
        for inst in &active {
            if inst.faces.is_empty()
                || !inst.faces.len().is_multiple_of(3)
                || inst.faces.len() > (u32::MAX / 12) as usize
            {
                return Err("Invalid triangle buffer".into());
            }
        }
        if !supported() {
            return Err("Hardware ray queries unavailable".into());
        }
        if active.is_empty() {
            if let Some(gpu) = self.gpu.as_mut() {
                gpu.evict_all_blases();
            }
            let mut empty = PackedFloat32Array::new();
            empty.resize((size * size) as usize);
            empty.fill(-1.0);
            return Ok(empty);
        }
        if self.gpu.is_none() {
            self.gpu = Some(GpuState::new()?);
            self.stats[0] += 1;
        }
        let gpu = self.gpu.as_mut().expect("GPU state initialized");

        let byte_len = size * size * 4;
        if gpu.output.is_none() || gpu.output_bytes != byte_len {
            gpu.free_uniform_set();
            if let Some(old_output) = gpu.output.take() {
                gpu.rd_mut().free_rid(old_output);
            }
            gpu.output_bytes = 0;
            let output = gpu.rd_mut().storage_buffer_create(byte_len);
            if !output.is_valid() {
                return Err("Output buffer allocation failed".into());
            }
            gpu.output = Some(output);
            gpu.output_bytes = byte_len;
            self.stats[3] += 1;
        }

        let tlas = self.update_scene(&active)?;
        let gpu = self.gpu.as_mut().expect("GPU initialized");
        let output = gpu.output.expect("Output buffer valid");
        let has_valid_set = match gpu.uniform_set {
            Some(set) => gpu.rd_mut().uniform_set_is_valid(set),
            None => false,
        };
        if !has_valid_set {
            gpu.uniform_set = None;
            let mut scene = RdUniform::new_gd();
            scene.set_uniform_type(UniformType::ACCELERATION_STRUCTURE);
            scene.set_binding(0);
            scene.add_id(tlas);
            let mut result = RdUniform::new_gd();
            result.set_uniform_type(UniformType::STORAGE_BUFFER);
            result.set_binding(1);
            result.add_id(output);
            let shader = gpu.shader;
            let set = gpu
                .rd_mut()
                .uniform_set_create(&array![&scene, &result], shader, 0);
            if !set.is_valid() {
                return Err("Uniform set creation failed".into());
            }
            gpu.uniform_set = Some(set);
        }
        let set = gpu.uniform_set.expect("Uniform set valid");
        let pipeline = gpu.pipeline;

        let view = PackedFloat32Array::from(&[origin.x, origin.y, origin.z, span]).to_byte_array();
        {
            let rd = gpu.rd_mut();
            let list = rd.compute_list_begin();
            rd.compute_list_bind_compute_pipeline(list, pipeline);
            rd.compute_list_bind_uniform_set(list, set, 0);
            rd.compute_list_set_push_constant(list, &view, 16);
            rd.compute_list_dispatch(list, size / 8, size / 8, 1);
            rd.compute_list_end();
            rd.submit();
            rd.sync();
        }

        let data = gpu.rd_mut().buffer_get_data(output);
        if data.len() != byte_len as usize {
            return Err("Incomplete depth buffer".into());
        }
        Ok(data.to_float32_array())
    }
}

impl Cache {
    // The compositor borrows the global device. Only the depth probe owns a
    // local device and may submit, synchronize or read buffers back.
    pub fn render_scene(
        &mut self,
        rd: Gd<RenderingDevice>,
        active: &[crate::Instance],
    ) -> Result<Rid, String> {
        if self.gpu.is_none() {
            self.gpu = Some(GpuState::with_device(rd, Rid::Invalid, Rid::Invalid, false));
        }
        if active.is_empty() {
            self.gpu.as_mut().unwrap().evict_all_blases();
            return Ok(Rid::Invalid);
        }
        self.update_scene(active)
    }

    fn update_scene(&mut self, active: &[crate::Instance]) -> Result<Rid, String> {
        let instance_count =
            u32::try_from(active.len()).map_err(|_| "Too many instances".to_string())?;
        let gpu = self.gpu.as_mut().expect("GPU initialized");
        let mut active_ids = HashSet::with_capacity(active.len());
        let mut retired_blases: Vec<(Rid, Rid)> = Vec::new();
        let mut scene_instances: Vec<(Rid, Transform3D, bool, bool)> =
            Vec::with_capacity(active.len());
        let mut current_scene: Vec<InstanceKey> = Vec::with_capacity(active.len());

        for inst in active {
            let id = inst.blas_key;
            if active_ids.insert(id) {
                let needs_build = gpu.blases.get(&id).is_none_or(|entry| {
                    // Packed arrays share storage until modified. Compare contents only
                    // when a new snapshot arrives, e.g. after Resource.changed or pose change.
                    let cached = entry.faces.as_slice();
                    let incoming = inst.faces.as_slice();
                    entry.dynamic != inst.dynamic
                        || (!std::ptr::eq(cached, incoming) && cached != incoming)
                });
                if needs_build {
                    let vertex_count = u32::try_from(inst.faces.len())
                        .map_err(|_| "Too many vertices".to_string())?;
                    let can_update_in_place = inst.dynamic
                        && gpu.blases.get(&id).is_some_and(|entry| {
                            entry.dynamic && entry.vertex_count == vertex_count
                        });
                    let mut updated_in_place = false;
                    if can_update_in_place {
                        let rd = gpu.rd.as_mut().expect("RenderingDevice missing");
                        if let Some(entry) = gpu.blases.get_mut(&id) {
                            if update_blas_in_place(rd, entry, &inst.faces).is_ok() {
                                let version = gpu.next_blas_version;
                                gpu.next_blas_version = gpu.next_blas_version.wrapping_add(1);
                                entry.version = version;
                                updated_in_place = true;
                            }
                        }
                    }
                    if !updated_in_place {
                        let (blas, vertex_buffer) =
                            match build_blas(gpu.rd_mut(), &inst.faces, inst.dynamic) {
                                Ok(built) => built,
                                Err(err) => {
                                    if !retired_blases.is_empty() {
                                        gpu.free_tlas();
                                        gpu.free_retired_blases(&mut retired_blases);
                                    }
                                    return Err(err);
                                }
                            };
                        let version = gpu.next_blas_version;
                        gpu.next_blas_version = gpu.next_blas_version.wrapping_add(1);
                        let entry = BlasEntry {
                            blas,
                            vertex_buffer,
                            faces: inst.faces.clone(),
                            version,
                            dynamic: inst.dynamic,
                            vertex_count,
                        };
                        if let Some(old) = gpu.blases.insert(id, entry) {
                            retired_blases.push((old.blas, old.vertex_buffer));
                        }
                        self.stats[1] += 1;
                    }
                }
            }
            let entry = &gpu.blases[&id];
            scene_instances.push((
                entry.blas,
                inst.transform,
                inst.transmissive,
                inst.reflection_only,
            ));
            current_scene.push(InstanceKey {
                blas_version: entry.version,
                transform: inst.transform,
                transmissive: inst.transmissive,
                reflection_only: inst.reflection_only,
            });
        }

        if gpu.tlas.is_none() || gpu.last_scene != current_scene {
            if gpu.tlas.is_none() || instance_count > gpu.tlas_capacity {
                gpu.free_tlas();
                let capacity = instance_count
                    .checked_next_power_of_two()
                    .unwrap_or(instance_count);
                let new_tlas = gpu.rd_mut().tlas_create(
                    capacity,
                    AccelerationStructureFlagBits::PREFER_FAST_TRACE_BIT,
                );
                if !new_tlas.is_valid() {
                    gpu.free_retired_blases(&mut retired_blases);
                    return Err("TLAS allocation failed".into());
                }
                gpu.tlas = Some(new_tlas);
                gpu.tlas_capacity = capacity;
            }
            let tlas = gpu.tlas.expect("TLAS created");
            let mut rd_instances: Array<Gd<RdAccelerationStructureInstance>> = Array::new();
            for &(blas, transform, transmissive, reflection_only) in &scene_instances {
                let mut instance = RdAccelerationStructureInstance::new_gd();
                instance.set_blas(blas);
                instance.set_transform(transform);
                if transmissive {
                    instance.set_mask(0x02);
                    instance.set_flags(AccelerationStructureInstanceFlagBits::FORCE_NO_OPAQUE_BIT);
                } else if reflection_only {
                    instance.set_mask(0x04);
                    instance.set_flags(AccelerationStructureInstanceFlagBits::FORCE_OPAQUE_BIT);
                } else {
                    instance.set_mask(0x01);
                    instance.set_flags(AccelerationStructureInstanceFlagBits::FORCE_OPAQUE_BIT);
                }
                // Godot 4.8 requires a nonzero range even for inline queries, which never
                // read a shader binding table. Encode count 1 and offset 0 (4.8 layout).
                instance.set_hit_sbt_range(1_i64 << 32);
                rd_instances.push(&instance);
            }
            if gpu.rd_mut().tlas_build(tlas, &rd_instances) != godot::global::Error::OK {
                gpu.free_tlas();
                gpu.free_retired_blases(&mut retired_blases);
                return Err("TLAS build failed".into());
            }
            gpu.last_scene = current_scene;
            self.stats[2] += 1;
        }

        let tlas = gpu.tlas.expect("TLAS valid");

        // RenderingDevice defers actual destruction until pending frames finish.
        gpu.free_retired_blases(&mut retired_blases);
        gpu.evict_stale_blases(&active_ids);
        Ok(tlas)
    }
}
