# Godot Hardware Ray Tracing

A Rust GDExtension for Godot 4.8. The first milestone is a synchronous,
orthographic hardware ray-query depth capture. Run the project to see a torus
and sphere colored by distance. The display uses the computed depth buffer.

## Build and run

Use standard-precision Godot 4.8, Vulkan Forward+, a ray-query capable GPU,
and stable Rust 1.94+ with a working linker. The pinned godot-rust crate
uses its 4.7 API subset on the 4.8 runtime.

On Windows x86-64 run `./build.ps1` from PowerShell, or run these commands
directly with Cargo on PATH. Close the project before replacing the DLL.

```powershell
cargo build --locked
New-Item -ItemType Directory -Force addons/hardware_raytracing/bin
Copy-Item target/debug/godot_rt.dll addons/hardware_raytracing/bin
godot --headless --import
godot --rendering-driver vulkan
```

Windows was tested using `cargo +stable-gnu build --locked` with the
stable-x86_64-pc-windows-gnu toolchain. For Linux x86-64 copy
`target/debug/libgodot_rt.so` into the same bin directory (untested).
The native binaries are local build products. Copy the built
`addons/hardware_raytracing` directory into a project and reopen it.
Godot registers the extension automatically. There is no editor toggle.

## Capture from GDScript

Call on the main thread after the nodes have entered the tree.

```gdscript
var rt := RtGeometry.new()
if rt.is_supported():
    var depth: PackedFloat32Array = rt.trace_depth(self, Vector3(0, 0, 4), 2.5, 512)
    if not depth.is_empty():
        print(depth[256 * 512 + 256])
```

The origin is the center of a square in world XY. Span is its width in world
units. Resolution must be a multiple of 8 from 8 through 4096. Rays point
along world -Z from pixel centers, with a range of 0.001 to 10000. Results
are row-major from the upper left, with -1 for misses. An empty array means
no geometry or capture failure.

`collect_faces(root)` collects visible MeshInstance3D descendants including
the root, applying world transforms. All triangles are opaque, double-sided
and static. No skinning, shader displacement, MultiMesh or Terrain3D support.
Each call builds a fresh local device, BLAS and TLAS, then waits for GPU
readback. Use small test scenes. This is a diagnostic, unsuitable for a frame
loop or a whole streamed world. A persistent render-thread implementation
and geometry cache are needed before adding live lighting effects.

## Verification

```powershell
godot --headless --script tests/probe.gd
godot --rendering-driver vulkan --script tests/probe.gd -- --require-rt
```

The first command checks scene collection. The second requires hardware
queries and checks both misses and nearest hits before and after moving a
box. Godot 4.8 on Windows can print `OpTypeRayQueryKHR is not supported yet.`
even when both GPU readbacks match. Check the PASS lines and exit status.
Godot 4.8 requires a nonzero hit shader table range even for inline queries.
The Rust code supplies the encoded zero-offset range for this version.
Recheck this workaround when changing engine versions.
