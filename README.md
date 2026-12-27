# Godot Hardware Ray Tracing

Godot Hardware Ray Tracing adds contact shading, sunlight shadows, reflected images and bounced light to a Godot 4.8 game. Godot draws the scene as usual. A node on your camera then traces rays against the meshes you select and combines the results with the camera image.

Imagine a boulder over a stream of lava. The lava can glow brightly while the underside of the rock stays grey. **Global illumination (GI)** lets orange light from the lava reach the rock. Where the rock rests on the bank, less light can reach the narrow gap. **Ambient occlusion (AO)** darkens that contact. The long shadow stretching across the bank comes from the rock blocking the sun.

On a polished floor, a ray travels in the direction you would look in a mirror. It can hit a lamp above the camera frame. The plugin can use the lamp’s material to estimate its reflection even though the camera cannot see the lamp itself.

[Interactive comparisons](https://scottdavis.github.io/godot_hardware_raytracing/) · [Editor guide](https://scottdavis.github.io/godot_hardware_raytracing/usage.html) · [GDScript example](https://scottdavis.github.io/godot_hardware_raytracing/usage.html#runtime) · [Developer reference](https://scottdavis.github.io/godot_hardware_raytracing/developer.html)

## Requirements

Use **standard-precision Godot 4.8**, **Forward+**, **Vulkan**, a single camera view and a GPU and driver that expose hardware ray queries. You can watch the comparisons on any device that plays the videos. Running the effects requires the native library for your platform.

Windows x86-64 with Vulkan was tested on a GeForce RTX 4080 SUPER. Linux x86-64 and universal macOS builds are available, but GPU rendering on those platforms is unverified. The macOS library is ad-hoc signed and lacks Apple notarization. Godot 4.8’s [D3D12 driver](https://github.com/godotengine/godot/blob/4.8-stable/drivers/d3d12/rendering_device_driver_d3d12.cpp#L6120-L6140) does not expose the required queries, even on a DXR-capable card. The [Vulkan driver](https://github.com/godotengine/godot/blob/4.8-stable/drivers/vulkan/rendering_device_driver_vulkan.cpp#L7501) passed on the same card.

## Explore the demo

1. Open the [releases](https://github.com/scottdavis/godot_hardware_raytracing/releases/latest) and download both **Source code (zip)** and the plugin ZIP for your platform from the same release. Choose 0.3.0 to follow this guide. The **all** archive includes all three native libraries.
2. Extract the source archive. With Godot closed, extract the plugin ZIP into the folder containing `project.godot`. Merge the two `addons` folders. On Windows you should now have `addons/hardware_raytracing/bin/godot_rt.dll`. Linux uses `libgodot_rt.so` and macOS uses `libgodot_rt.dylib`.
3. In Godot’s Project Manager, import that `project.godot`. Open the project and wait for shader imports to finish. Press **F5** to run `ao_demo.tscn`.
4. In the caldera, press **P** to freeze the lava and sunlight. Press **G** and watch the underside of a rock beside the lava. The orange tint should change while the stream stays bright.
5. Press **B** to visit the courtyard and **R** to reset the view. Press **F** to compare the polished floor with reflections off and on. With reflections on, press **O**. The overhead strips should appear and disappear while the ball stays reflected.

Drag to orbit, scroll to zoom and press **H** to hide the controls. Compare contact shading with **Space**, sunlight shadows with **S** and temporal filtering with **T**.

## Install the plugin

1. Close Godot. Extract the [plugin ZIP](https://github.com/scottdavis/godot_hardware_raytracing/releases/latest) beside your game’s `project.godot`. Only `addons/hardware_raytracing/` belongs in your game. Keep its scripts, shaders and native library together.
2. Open the project in Forward+ with Vulkan. Wait for imports to finish. Godot loads the extension automatically. There is no plugin checkbox.
3. Group a floor and a brightly colored box under a `Node3D` named `Geometry`. Light the box and aim the current `Camera3D` at the point where it meets the floor.
4. Add a `RayTracedAO` child to the camera and drag `Geometry` into **Scene Root** in the Inspector. Run the scene. Toggle **Active** on the running node in the Remote scene tree to compare the shading at the base of the box.
5. Give the floor a `StandardMaterial3D` with roughness 0.05. Set **Reflection Strength** to 0.8 on the effect and run again. You should see the box reflected in the floor.

If nothing changes, check the [scene layout and troubleshooting guide](https://scottdavis.github.io/godot_hardware_raytracing/usage.html#support). Keep the game’s usual lighting available when the renderer cannot run the effect.

## Compare the results

The six videos use Vulkan Forward+ with 4× MSAA. In the four split-screen videos, each side shows its own frame rate and Godot-reported video memory. These measurements describe the recorded scenes on one GPU. Measure your own game from the same camera position with each effect on and off.

[See contact shading without the glow](https://scottdavis.github.io/godot_hardware_raytracing/#contacts) · [Compare bounced light](https://scottdavis.github.io/godot_hardware_raytracing/#bounce)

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

## [Compare global illumination off and on](https://scottdavis.github.io/godot_hardware_raytracing/#bounce-film)

[![GI off and on with measured frame rate and video memory](docs/gi-poster.jpg)](https://scottdavis.github.io/godot_hardware_raytracing/#bounce-film)

The split-screen video holds AO and sun shadows constant. The right half traces
eight diffuse rays per half-resolution site. GI reuses the existing lighting
buffers, so Godot reports the same VRAM in both modes. The 7×7 GI filter
weights samples by depth and surface orientation independently of AO.


## Add ambient occlusion and sunlight to a camera

Use the [editor workflow](https://scottdavis.github.io/godot_hardware_raytracing/usage.html#effects) to adjust the reach of contact shading and softness of the sun shadow. The [runtime example](https://scottdavis.github.io/godot_hardware_raytracing/usage.html#runtime) shows how to check support, switch reflections and restore the camera.

## Contact shadows under rocks and grass

[Drag the divider over the grass in Starfall](https://scottdavis.github.io/godot_hardware_raytracing/#vegetation) to compare contact shadows off and at 50% strength in [Aetherion](https://aetherion-game.com/).

Keep Godot's directional shadows enabled and assign the same light to **Sun**.
Turn on **Contact Shadows** to trace short rays toward the light. This replaces
the plugin's long sun rays while Godot continues to draw the larger shadows.
Start with **Contact Distance** at 0.8 m and **Contact Strength** at 0.35.

**Vegetation Contacts** uses camera depth to include visible grass and leaf
cutouts, including GPU particles and MultiMesh instances. It fades out between
16 and 24 m of camera depth. [Set up vegetation and check the result](https://scottdavis.github.io/godot_hardware_raytracing/usage.html#contacts).

## Ray-traced reflections

A mirror ray can hit something outside the camera view. Learn [how the plugin estimates its color](https://scottdavis.github.io/godot_hardware_raytracing/advanced.html#reflections) and why roughness changes brightness.

## Ray-traced transparency (glass and water)

[Set up a glass pane or water mesh](https://scottdavis.github.io/godot_hardware_raytracing/advanced.html#glass) and check the difference between letting light through a surface and bending it.

## Animated characters and metallic reflections

[Check a character in a polished surface](https://scottdavis.github.io/godot_hardware_raytracing/advanced.html#characters), then review the [pose and texture limits](https://scottdavis.github.io/godot_hardware_raytracing/developer.html#materials) if you use custom materials.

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

## Depth diagnostic

Run `demo.tscn` separately to see which surfaces rays hit. The [depth viewer reference](https://scottdavis.github.io/godot_hardware_raytracing/developer.html#depth-diagnostic) explains the colors, coordinates and cache counters.

## Verification

Start with `godot --rendering-driver vulkan --script tests/probe.gd -- --require-rt`. Check for PASS and a zero exit code. The [full verification procedure](https://scottdavis.github.io/godot_hardware_raytracing/developer.html#verification) covers headless checks, GPU rendering, MSAA and benchmarking.

The [native workflow](https://github.com/scottdavis/godot_hardware_raytracing/actions/workflows/native.yml) builds pull requests
and code changes on main. A maintainer can push a tag such as `plugin-0.1.0`
to publish all four ZIPs and SHA256SUMS after every build passes.

## License

The plugin, demo code and documentation use the [MIT License](LICENSE).
The Forgefire meshes in `caldera/` are separate game assets and are excluded from this license.
