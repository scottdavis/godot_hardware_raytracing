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

// Own the local device for one synchronous capture. Release dependent RIDs first.
struct Capture {
    device: Option<Gd<RenderingDevice>>,
    resources: Vec<Rid>,
}
impl Drop for Capture {
    fn drop(&mut self) {
        if let Some(mut rd) = self.device.take() {
            for rid in self.resources.drain(..).rev() {
                rd.free_rid(rid);
            }
            rd.free();
        }
    }
}

pub fn trace(
    faces: PackedVector3Array,
    origin: Vector3,
    span: f32,
    size: u32,
) -> Result<PackedFloat32Array, String> {
    if faces.is_empty()
        || !faces.len().is_multiple_of(3)
        || faces.len() > (u32::MAX / 12) as usize
        || !(8..=4096).contains(&size)
        || !size.is_multiple_of(8)
        || !origin.is_finite()
        || !span.is_finite()
        || span <= 0.0
    {
        return Err("Invalid triangles, origin, span or resolution".into());
    }
    if !supported() {
        return Err("Hardware ray queries unavailable".into());
    }
    let mut capture = Capture {
        device: RenderingServer::singleton().create_local_rendering_device(),
        resources: Vec::new(),
    };
    let rd = capture.device.as_mut().ok_or("No local device")?;
    if !rd.has_feature(Features::RAY_QUERY) {
        return Err("No local ray query support".into());
    }
    let mut keep = |rid: Rid| -> Result<Rid, String> {
        if !rid.is_valid() {
            return Err(format!("GPU allocation {} failed", capture.resources.len()));
        }
        capture.resources.push(rid);
        Ok(rid)
    };
    let mut source = RdShaderSource::new_gd();
    source.set_stage_source(ShaderStage::COMPUTE, include_str!("query.comp"));
    let spirv = rd
        .shader_compile_spirv_from_source(&source)
        .ok_or("Shader compilation failed")?;
    let error = spirv.get_stage_compile_error(ShaderStage::COMPUTE);
    if !error.is_empty() {
        return Err(error.to_string());
    }
    let shader = keep(rd.shader_create_from_spirv(&spirv))?;
    let pipeline = keep(rd.compute_pipeline_create(shader))?;
    let bytes = faces.to_byte_array();
    let buffer = keep(
        rd.vertex_buffer_create_ex(bytes.len() as u32)
            .data(&bytes)
            .creation_bits(
                BufferCreationBits::DEVICE_ADDRESS_BIT
                    | BufferCreationBits::ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT,
            )
            .done(),
    )?;
    let mut geometry = RdAccelerationStructureGeometry::new_gd();
    geometry.set_vertex_buffer(buffer);
    geometry.set_vertex_stride(12);
    geometry.set_vertex_count(faces.len() as u32);
    geometry.set_vertex_format(DataFormat::R32G32B32_SFLOAT);
    geometry.set_flags(AccelerationStructureGeometryFlagBits::OPAQUE_BIT);
    let flags = AccelerationStructureFlagBits::PREFER_FAST_TRACE_BIT;
    let blas = keep(rd.blas_create(&array![&geometry], flags))?;
    if rd.blas_build(blas) != godot::global::Error::OK {
        return Err("BLAS build failed".into());
    }
    let mut instance = RdAccelerationStructureInstance::new_gd();
    instance.set_blas(blas);
    instance.set_transform(Transform3D::IDENTITY);
    instance.set_mask(255);
    // Godot 4.8 requires a nonzero range even for inline queries, which never
    // read a shader binding table. Encode count 1 and offset 0 (4.8 layout).
    instance.set_hit_sbt_range(1_i64 << 32);
    let tlas = keep(rd.tlas_create(1, flags))?;
    if rd.tlas_build(tlas, &array![&instance]) != godot::global::Error::OK {
        return Err("TLAS build failed".into());
    }
    let output = keep(rd.storage_buffer_create(size * size * 4))?;
    let mut scene = RdUniform::new_gd();
    scene.set_uniform_type(UniformType::ACCELERATION_STRUCTURE);
    scene.set_binding(0);
    scene.add_id(tlas);
    let mut result = RdUniform::new_gd();
    result.set_uniform_type(UniformType::STORAGE_BUFFER);
    result.set_binding(1);
    result.add_id(output);
    let set = keep(rd.uniform_set_create(&array![&scene, &result], shader, 0))?;
    let view = PackedFloat32Array::from(&[origin.x, origin.y, origin.z, span]).to_byte_array();
    let list = rd.compute_list_begin();
    rd.compute_list_bind_compute_pipeline(list, pipeline);
    rd.compute_list_bind_uniform_set(list, set, 0);
    rd.compute_list_set_push_constant(list, &view, 16);
    rd.compute_list_dispatch(list, size / 8, size / 8, 1);
    rd.compute_list_end();
    rd.submit();
    rd.sync();
    let data = rd.buffer_get_data(output);
    if data.len() != (size * size * 4) as usize {
        return Err("Incomplete depth buffer".into());
    }
    Ok(data.to_float32_array())
}
