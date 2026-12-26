# Godot Hardware Ray Tracing

A Rust GDExtension and Forward+ compositor effect for Godot 4.8.

**Use Vulkan Forward+.** DirectX 12 supports DXR,
but [Godot 4.8’s D3D12 driver](https://github.com/godotengine/godot/blob/4.8-stable/drivers/d3d12/rendering_device_driver_d3d12.cpp#L6120-L6140)
does not expose the ray queries this plugin needs. On the same RTX 4080 SUPER,
the [Vulkan driver](https://github.com/godotengine/godot/blob/4.8-stable/drivers/vulkan/rendering_device_driver_vulkan.cpp#L7501)
passed the reflection test and D3D12 skipped it. The plugin checks the renderer
capability at runtime. Installing a native library alone does not enable tracing.

[Installation and GDScript examples](https://scottdavis.github.io/godot_hardware_raytracing/usage.html)

All six videos use 4× MSAA on Vulkan Forward+. The four split-screen comparisons show FPS and video memory for each side.

## [Open the interactive lighting demo ↗](https://scottdavis.github.io/godot_hardware_raytracing/)

**GI means global illumination.** The lava glows on both sides. With GI enabled,
its orange light also reaches nearby rocks.

[Watch GI off vs. on with FPS and VRAM](https://scottdavis.github.io/godot_hardware_raytracing/#bounce-film) · [See contact shadows without the glow](https://scottdavis.github.io/godot_hardware_raytracing/#contacts)

Drag across the boulder to reveal the orange light bouncing off the lava.
Choose a lighting effect, then select **Slider** or **Video**. Expand the settings below each comparison for capture details.

## [Drag to compare off-screen reflections](https://scottdavis.github.io/godot_hardware_raytracing/#offscreen)

[![The ball reflects on both sides. Only the right side reflects the overhead lights.](docs/offscreen-poster.jpg)](https://scottdavis.github.io/godot_hardware_raytracing/#offscreen-film)

[Watch the 12-second comparison with FPS and VRAM](https://scottdavis.github.io/godot_hardware_raytracing/#offscreen-film)
· [Download the 1080p video](https://raw.githubusercontent.com/scottdavis/godot_hardware_raytracing/main/docs/offscreen.mp4)

The blue ball reflects in both views. Look below it for three cyan and amber
strips. The lights stay above the camera frame throughout both shots.

## [Drag to compare ray-traced reflections](https://scottdavis.github.io/godot_hardware_raytracing/#reflections)

[![Courtyard reflections off and on with FPS and VRAM](docs/reflections-poster.jpg)](https://scottdavis.github.io/godot_hardware_raytracing/#reflection-film)

[Watch the 12-second comparison with FPS and VRAM](https://scottdavis.github.io/godot_hardware_raytracing/#reflection-film)
· [Download the 1080p video](https://raw.githubusercontent.com/scottdavis/godot_hardware_raytracing/main/docs/reflections.mp4)

Follow the gold band on the rolling ball and its reflection in the floor.
Both views use the same camera path and lighting. Only ray-traced reflections change.

## [Watch SSAO vs. ray-traced AO with FPS and VRAM](https://scottdavis.github.io/godot_hardware_raytracing/#film)

[![Side-by-side video with Godot SSAO on the left and ray-traced AO on the right, including FPS and VRAM](docs/ao-poster.jpg)](https://scottdavis.github.io/godot_hardware_raytracing/#film)

[Download the 1080p comparison](https://raw.githubusercontent.com/scottdavis/godot_hardware_raytracing/main/docs/ao-performance.mp4)

Both sides use a 1.2 m radius with GI and sun shadows off. The RT pass uses eight
rays per half-resolution site and also darkens emission. Each panel shows the
same center crop from a 2560 × 1440 internal render on an RTX 4080 SUPER.

The overlays show FPS and Godot-reported video memory sampled every half second
in separate uncapped runs along the same path, without video capture overhead.
The finished video plays at 30 fps.

### [Compare global illumination off and on](https://scottdavis.github.io/godot_hardware_raytracing/#bounce-film)

[![GI off and on with measured frame rate and video memory](docs/gi-poster.jpg)](https://scottdavis.github.io/godot_hardware_raytracing/#bounce-film)

The split-screen video holds AO and sun shadows constant. The right half traces
eight diffuse rays per half-resolution site. GI reuses the existing lighting
buffers, so Godot reports the same VRAM in both modes. The 7×7 GI filter
weights samples by depth and surface orientation independently of AO.

## Explore the demo

The demo opens in the obsidian caldera. Follow the lava upstream and watch
the sunlight move across the edges of the split rocks. Press P to freeze
the light and lava, H to hide the controls, or B to switch to the courtyard.
The standalone window fits the display up to 1920 × 1080 and targets a
2560-pixel internal width with up to 2× supersampling.

The six Forgefire meshes in `caldera/` are demo assets from the game project.
Only copy `addons/hardware_raytracing/` when installing the plugin.
Press G to compare bounced light on the banks of the lava stream.
Watch the floating basalt pieces as they move. Their changing transforms
update the ray tracing scene, while the lava shader animates the emission.

- S toggles sunlight shadows. Watch the long shadows cast by the columns.
- Space toggles ambient occlusion (AO). Look under the spheres and in corners.
- T toggles temporal denoising. Compare grain along soft shadow edges.
- Drag to orbit, scroll to zoom and press R to reset the camera.

## Install the plugin

Download the [latest plugin release](https://github.com/scottdavis/godot_hardware_raytracing/releases/latest).
Choose the **all** ZIP for cross-platform projects, or pick Windows x86-64
(DLL), Linux x86-64 (SO), or universal macOS (Apple silicon and Intel dylib).
Extract beside `project.godot` with Godot closed, then reopen the project.
For the demo, extract the source archive first and add the plugin ZIP there.

CI loads each native library and checks its entry point. Hardware effects
require a renderer and GPU with ray queries. Windows Vulkan is GPU-tested.
Linux and macOS rendering are unverified. The macOS library is ad-hoc
signed and has no Apple notarization.

The [native workflow](https://github.com/scottdavis/godot_hardware_raytracing/actions/workflows/native.yml) builds pull requests
and code changes on main. A maintainer can push a tag such as `plugin-0.1.0`
to publish all four ZIPs and SHA256SUMS after every build passes.

## Build and run

Use standard-precision Godot 4.8, Vulkan Forward+, a ray-query capable GPU,
and stable Rust 1.94+ with a working linker. The pinned godot-rust crate
uses its 4.7 API subset on the 4.8 runtime.

On Windows x86-64 run `./build.ps1` from PowerShell, or run these commands
directly with Cargo on PATH. Close the project before replacing the DLL.

```powershell
cargo build --release --locked
New-Item -ItemType Directory -Force addons/hardware_raytracing/bin
Copy-Item target/release/godot_rt.dll addons/hardware_raytracing/bin
godot --headless --import
godot --rendering-driver vulkan
```

Windows was tested using `cargo +stable-gnu build --release --locked` with the
stable-x86_64-pc-windows-gnu toolchain. For Linux x86-64 copy
`target/release/libgodot_rt.so` into the same bin directory (untested).
For macOS, use `target/release/libgodot_rt.dylib`. Copy the built
`addons/hardware_raytracing` directory into a project and reopen it.
Godot registers the extension automatically. There is no editor toggle.

## Ray-traced reflections

Reflections require plugin 0.2.0 or later.

Press **F** to compare reflections on polished obsidian. For a clearer view,
press **B** for the courtyard, reset the camera with **R**, then press **O**.
Watch the cyan and amber strips in the floor. The actual lights are above
the camera frame. The ball stays reflected when off-screen hits are disabled.
Reflections start enabled in both demos on supported hardware. For a custom
camera, set these properties on its RayTracedAO node.

```gdscript
ao.reflection_strength = 0.8
ao.reflection_distance = 24.0
ao.reflection_max_roughness = 0.45
ao.offscreen_reflections = true
```

Strength defaults to zero. Each eligible pixel traces one full-resolution
mirror ray against the scene geometry, even with half-resolution AO enabled.
Visible hits use the lit camera image. When the closest hit is outside the
frame or behind another surface, the plugin can use a per-instance color
from the same geometry snapshot. Rebuild the native library and restart
Godot to enable this path. Older builds retain visible-only reflections.

The fallback adds emission to a fraction of linear albedo.
Set `ao.offscreen_ambient` to match the room (default 0.18, zero in darkness).
Unshaded surfaces use full albedo. It does not sample
textures, evaluate custom shaders, or reproduce shadows on the hit.
For textures, custom shaders or multiple surfaces without a single material override, set an
explicit linear HDR color on the MeshInstance3D, for example
`panel.set_meta("rt_reflection_color", Color(2.0, 0.3, 0.05))`.
Unsupported hits without a color still block rays. Hiding a node removes
it from the traced scene entirely.

Roughness reduces brightness without
blurring the image. The shader uses a fixed 4% reflectance at normal incidence
because the compositor lacks metallic data. Metals can look too dim or lack
their tint. Reflections add to existing environment and probe highlights.
Disable screen-space reflections to avoid doubling the same highlights.

## Ray-traced transparency (glass and water)

Rays can traverse bounded transmissive surfaces (glass and water) instead of
stopping as opaque blockers, while opaque-only scenes remain on the hardware
`gl_RayFlagsOpaqueEXT` fast path automatically.

- **Automatic `BaseMaterial3D` classification:** Shaded dielectric materials
  (`blend_mode == MIX`, `metallic < 0.5`, no billboard/proximity/pixel-alpha fade)
  with `TRANSPARENCY_ALPHA` or `TRANSPARENCY_ALPHA_DEPTH_PRE_PASS` (including
  glTF glass imports, `0.01 < albedo.a < 0.99`, `roughness <= 0.6`), or with
  `refraction_enabled`, are marked non-opaque (`FORCE_NO_OPAQUE_BIT`) in the TLAS.
  Multi-surface meshes with both opaque and glass surfaces keep all opaque surfaces
  in one opaque BLAS/instance and split out each transmissive surface into its own
  transmissive instance.
- **Explicit custom-shader override:** Custom `ShaderMaterial` water or glass
  meshes can set a linear RGB transmittance `[0..1]` per channel on the
  `MeshInstance3D`: `mesh.set_meta("rt_transmission_color", Color(0.2, 0.7, 0.65))`.
  Setting `Color(0, 0, 0)` explicitly forces a mesh opaque.
- **What stays excluded/opaque:** Alpha cutouts (`TRANSPARENCY_ALPHA_SCISSOR`,
  `TRANSPARENCY_ALPHA_HASH`), additive/subtractive/multiplicative blends, unshaded
  VFX/billboards, and untagged custom shaders are never marked transmissive.
- **Per-ray behavior and bounds:** Up to `max_transmissive_hits` (1..4, default 4;
  capped at 16 candidate steps) distinct transmissive instances are traversed per
  ray, deduplicating repeated hits on the same instance (such as front/back faces
  of a thin glass slab). Reflections and diffuse GI attenuate and tint light from
  opaque surfaces behind the glass/water by the product of per-channel transmission
  colors (with reflections also compositing front-to-back fallback surface radiance).
  AO and sun shadows use Rec.709 luminance-weighted transmittance while letting any
  opaque blocker behind the glass/water fully occlude the ray. Set
  `ao.transparent_rays = false` to revert to the opaque fast path.
- **Limitations (vs. full physical refraction):** Rays travel straight through
  transmissive surfaces without Snell bending, dispersion, total internal reflection,
  caustics, or per-pixel texture alpha sampling. AO and sun shadow visibility remain
  scalar rather than colored. Multi-surface meshes without `material_override` only
  split transmissive `BaseMaterial3D` surfaces; custom shader overrides apply per
  `MeshInstance3D`. Older native libraries without `has_transmissive` /
  `transmission_materials` stay ABI-compatible and run the opaque fast path.

## Animated characters and metallic reflections

- **Live CPU skinning & `SkeletonModifier3D` capture:** Skinned `MeshInstance3D`
  nodes (or proxies with `rt_skin` / `rt_skeleton` metadata, gated on
  `RtGeometry.supports_skinned_proxies()`) are posed on CPU with bounded LRU
  rest-mesh, bind-map, and posed-mesh caches (invalidated on `Mesh.changed`,
  `Skin.changed`, and `Skeleton3D.bone_list_changed`). For rigs with
  `SkeletonModifier3D` children, final global bone poses are captured during
  `skeleton_updated` — the same moment `BoneAttachment3D` syncs equipment — with
  bounded frame-age staleness and clean signal disconnection on hide/free.
  Both `BLEND_SHAPE_MODE_NORMALIZED` and `BLEND_SHAPE_MODE_RELATIVE` are supported.
- **Metallic F0 & texture sampling bounds:** `CompressedTexture2D` (`.ctex`
  `GST2` v1) textures are sampled directly from CPU mipmaps via `FileAccess`
  with zero GPU sync. Because `ImageTexture.get_image()` invokes
  `RenderingServer.texture_2d_get()` (GPU/render-thread sync), `ImageTexture`
  sampling is explicitly bounded to small textures (`<= 256x256` pixels) and
  capped per snapshot frame (`<= 8` new readbacks/frame); larger runtime
  textures skip readback and should use `CompressedTexture2D` or explicit
  `rt_reflection_color` / `rt_surface_material` metadata. Texture and metallic
  parameter caches use single-entry LRU eviction (no cache-wide flush cliffs).

## Add ambient occlusion and sunlight to a camera

Attach a RayTracedAO node to a Camera3D and set its scene_root to a small
subtree of opaque MeshInstance3D nodes. Alternatively, create it at runtime.

```gdscript
var ao := RayTracedAO.new()
ao.scene_root = self
ao.radius = 1.5
ao.strength = 0.85
ao.samples = 8
ao.half_resolution = true
ao.sun = $DirectionalLight3D
ao.sun_angle = 1.5
ao.sun_samples = 2
ao.gi_strength = 1.0
ao.gi_samples = 3
ao.gi_distance = 6.0
ao.temporal = true
$Camera3D.add_child(ao)
if ao.is_supported():
    ao.sun.shadow_enabled = false
```

Radius and bias use world units. Increase bias for self-shadow artifacts,
or lower radius to keep darkening close to contacts. More samples reduce
noise at higher GPU cost. Set active to false to bypass the effect.
Use a single-view Forward+ camera. Starting with 0.2.1, 3D MSAA switches
the effect to the final resolved image after transparency. This keeps the
lighting visible at 2x, 4x and 8x, but transparent surfaces can pick up lighting
from the opaque depth behind them. Reflections and AO can affect nameplates,
water and particles. GI and reflection rays can also sample their colors. With MSAA off, lighting runs before
transparency. Keep MSAA off on older releases. The effect appends
to the existing camera or world effects and restores the original camera
compositor on removal. Unsupported devices skip the pass.

The sun is optional. Its local +Z axis points toward the light. Set
`sun_angle` to the angular radius in degrees (zero gives hard shadows),
`sun_distance` to the maximum ray length in world units, and `sun_strength`
to control darkening. Use `strength = 0` for sunlight alone. Avoid double
shadows by disabling raster shadows on that light while ray tracing is active.
The host controls the light, so restore its previous setting when removing
the effect or switching to an unsupported camera.

Diffuse GI is opt-in (`gi_strength` defaults to zero). It sends
`gi_samples` cosine-weighted rays per pixel up to `gi_distance` world
units. The closest hardware intersection must match the camera depth
before the shader samples the opaque HDR color there. This gives one
bounce from visible surfaces, including animated emission. Offscreen
and camera-occluded hits contribute no light. The receiver uses a fixed 22% diffuse reflectance because the pass lacks
a material albedo buffer. Glossy highlights can bleed into GI.
The sampled lighting precedes this compositor's AO and sun shadows.

The main thread snapshots visible mesh instances. The render thread reuses
the Rust acceleration structure cache and traces against world-space geometry.
Full resolution uses a 5x5 bilateral filter. Set `half_resolution` to
trace AO, sun and GI at one site per 2x2 block. This mode uses a 3x3
filter and full-resolution depth and normals for reconstruction.
The demo enables this by default. Thin features may lose shading. Temporal filtering
reprojects the previous visibility and indirect color using the camera transform.
`history_weight` controls how much history survives. Setting it to zero
keeps the sampling pattern changing for comparison. Turning `temporal` off
freezes the pattern. Four RGBA16F history textures require 32 bytes per pixel
at trace resolution, plus 8 bytes for the unfiltered result. Half
resolution reduces this working set by 75%.

This pass multiplies the already-lit scene color, so shadows
can also dim ambient light, other lights and emission. It does not replace
the directional light calculation inside Forward+. Moving objects have no
per-object motion vectors and can show residual trails. Keep alpha-cutout foliage,
particles and unrelated transparent effects outside the traced subtree; glass and
water surfaces can be included for bounded ray transmission. Alpha testing,
skinning and view-layer filtering are unsupported.

## Depth diagnostic

Open demo.tscn separately for the orthographic distance viewer. Mint indicates
near surfaces, purple indicates far surfaces and navy means a miss. Space
pauses motion, drag pans, the wheel zooms and R resets. The counters show
GPU resource builds, which should stay constant during a paused pan.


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
godot --headless --script tests/courtyard.gd
godot --headless --script tests/probe.gd
godot --rendering-driver vulkan --script tests/probe.gd -- --require-rt
godot --rendering-driver vulkan --script tests/cache_probe.gd -- --require-rt
godot --rendering-driver vulkan --script tests/live.gd
godot --rendering-driver vulkan --script tests/ao.gd -- --require-rt
godot --rendering-driver vulkan --script tests/sun.gd -- --require-rt
godot --rendering-driver vulkan --script tests/courtyard.gd -- --require-rt
godot --rendering-driver vulkan --script tests/gi.gd -- --require-rt
godot --rendering-driver vulkan --script tests/reflections.gd -- --require-rt
godot --rendering-driver vulkan --script tests/reflections.gd -- --require-rt --half
godot --rendering-driver vulkan --script tests/offscreen.gd -- --require-rt
godot --rendering-driver vulkan --script tests/offscreen.gd -- --require-rt --half
godot --render-thread separate --rendering-driver vulkan --script tests/offscreen.gd -- --require-rt --half
godot --rendering-driver vulkan --script tests/caldera.gd -- --require-rt
godot --rendering-driver vulkan --script tests/ao.gd -- --require-rt --msaa=4
godot --rendering-driver vulkan --script tests/gi.gd -- --require-rt --msaa=4 --half
godot --rendering-driver vulkan --script tests/sun.gd -- --require-rt --msaa=4 --half
godot --rendering-driver vulkan --script tests/offscreen.gd -- --require-rt --msaa=4 --half
godot --rendering-driver vulkan --script tests/transparency.gd -- --require-rt
godot --rendering-driver vulkan --script tests/transparency.gd -- --require-rt --msaa=4 --half
godot --rendering-driver vulkan --script tests/characters_metals.gd -- --require-rt
godot --rendering-driver vulkan --script tests/characters_metals.gd -- --require-rt --msaa=4 --half
godot --render-thread separate --rendering-driver vulkan --script tests/characters_metals.gd -- --require-rt --msaa=4 --half
godot --render-thread separate --rendering-driver vulkan --script tests/offscreen.gd -- --require-rt --msaa=4 --half
godot --rendering-driver vulkan --script tests/ao_benchmark.gd
```

To exercise the experimental dedicated render thread, add `--render-thread separate` before `--script`. On Windows with Godot 4.8 Mono and Vulkan, even an empty project logged a `RenderingDevice.finalize` error and two leaked objects on shutdown in this mode. The default thread mode exited cleanly.

The benchmark reports median whole-frame time over three 180-frame runs
of the same animation with GI and sunlight shadows disabled. Subtract the
AO-off median for incremental cost. Use a release DLL and an idle desktop.
Append `--half` after `--require-rt` for half-resolution GI and sun tests.

The headless checks exercise scene collection, edits and listener cleanup.
The Vulkan checks verify distances, resource reuse, independent demo controls,
contact shading, moving shadows and render target resizing. The GI test
switches emitter color, shortens the ray distance and inserts a blocker
excluded from the camera. The caldera test measures AO changes between
two flow positions using an unoccluded reference for each. The sunlight test
measures frame-to-frame brightness changes along a soft shadow edge using
one jittered ray per pixel, first with no history and then with history.
Godot 4.8 on Windows can print `OpTypeRayQueryKHR is not supported yet.`
even when both GPU readbacks match. Check the PASS lines and exit status.
Godot 4.8 requires a nonzero hit shader table range even for inline queries.
The Rust code supplies the encoded zero-offset range for this version.
Recheck this workaround when changing engine versions.

## License

The plugin, demo code and documentation use the [MIT License](LICENSE).
The Forgefire meshes in `caldera/` are separate game assets and are excluded from this license.
