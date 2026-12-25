# Godot Hardware Ray Tracing

A Rust GDExtension for Godot 4.8 with persistent hardware ray queries.
Run the project to see an animated torus and sphere colored by distance.
Press Space to freeze motion, drag to pan, scroll to zoom and press R to
reset. Watch the build counters while moving the view with motion paused.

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
a capture failure. An empty scene returns only misses.

Keep one RtGeometry alive across captures. Each call walks the supplied
subtree for visible MeshInstance3D nodes and updates their transforms.
Shared meshes use one local-space triangle snapshot and one bottom-level
acceleration structure (BLAS). Resource.changed invalidates the snapshot.
If a custom mesh changes without emitting that signal, call clear_cache().
Moving a rigid instance updates the top-level structure (TLAS). Panning
or zooming alone requires neither structure to be rebuilt.

`cache_stats()` returns cumulative counts in this order — pipeline builds,
BLAS builds, TLAS builds and output buffer allocations. `clear_cache()`
releases resources and resets counters. Dropping the session also releases
its resources. `collect_faces(root)` returns visible world-space triangles.

This diagnostic still waits for GPU readback on the main thread. The demo
uploads the depth buffer to a texture for visualization. It is intended
for small scenes. It does not integrate into the Forward+ compositor.
Triangles are opaque and double-sided. Skinning, shader displacement,
MultiMesh and Terrain3D are outside the current scope.

## Verification

```powershell
godot --headless --script tests/geometry.gd
godot --headless --script tests/probe.gd
godot --rendering-driver vulkan --script tests/probe.gd -- --require-rt
godot --rendering-driver vulkan --script tests/cache_probe.gd -- --require-rt
godot --rendering-driver vulkan --script tests/live.gd
```

The headless checks exercise scene collection, edits and listener cleanup.
The Vulkan checks verify distances and resource reuse across captures.
Godot 4.8 on Windows can print `OpTypeRayQueryKHR is not supported yet.`
even when both GPU readbacks match. Check the PASS lines and exit status.
Godot 4.8 requires a nonzero hit shader table range even for inline queries.
The Rust code supplies the encoded zero-offset range for this version.
Recheck this workaround when changing engine versions.
