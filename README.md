# Voxel-PathTracer

Real-time 3D path-traced destructible voxel sandbox running on both DirectX 12 and Vulkan from the same HLSL compute shaders, with no external C++ libraries or assets.

## Overview

- **Dual GPU backends**: native DX12 and Vulkan compute sharing one shader codebase (`--backend dx12` or `--backend vk`), loading `vulkan-1.dll` directly so no Vulkan SDK is needed.
- **Sparse voxel world**: `512x256x512` micro-voxel brickmap generated procedurally on the GPU with three scenes - sunlit stone courtyard, lava canyon bridge and watchtower, and crystal cavern.
- **Destruction and physics**: falling sand and rubble, flowing water and lava (water + lava forms obsidian and steam), spreading fire on wood, chain-reaction TNT, flying debris particles, and structural collapse when supports are blown out.
- **Path tracing**: hierarchical ray traversal, soft area sun and emissive lights via ReSTIR, multi-bounce global illumination, reflective/refractive water with caustics, volumetric sun shafts, SVGF denoising, HDR bloom, and a shader-rendered HUD.

## Build

Requires Windows with Visual Studio (C++ toolset). The build script automatically fetches a local copy of DXC into `tools/dxc/`.

```powershell
powershell -ExecutionPolicy Bypass -File build.ps1
```

## Run

- `run.bat` - interactive window using DirectX 12
- `run_vk.bat` - interactive window using Vulkan

Or run the executable directly:

```powershell
.\build\voxel_pt.exe --backend dx12
.\build\voxel_pt.exe --backend vk
```

Useful flags:
- `--scene 1|2|3` - pick starting scene
- `--width W --height H` - set window or render resolution
- `--benchmark N` - headless 1080p GPU timing run over `N` frames
- `--capture` - save 1080p PNG renders of scenes and debug views to `renders/`

## Controls

- `WASD` / `Q` `E` / `Shift` - move (`Tab` switches Fly / Orbit)
- Right-click drag / Scroll - look or orbit / adjust speed or zoom
- Left-click - use active tool (`B` blast, `L` laser, `M` brush, `T` or `,` `.` cycle material, `[` `]` radius)
- `1` `2` `3` - switch scene
- Arrow keys / `U` `J` - rotate sun angle
- `V` - cycle debug views (Path-Traced, Indirect GI, Albedo + Normals, Ray Steps + Active Bricks)
- `P` pause, `R` reset, `H` toggle HUD, `C` or `F2` screenshot, `F11` fullscreen, `Esc` quit
