# Changelog

## 0.3.2

- Cheaper quaternion expansion in the skinning shader.
- The full suite (546 headless checks, 42 GPU comparisons) also passes on
  Windows with Godot 4.8 on Vulkan, native core included.

## 0.3.1

First public version.

- Bone animation textures on MultiMesh (`MobBaker`, `MobRig`, `MobCrowd`),
  quaternion or 3x4 matrix encoding, guard rows, two-clip crossfade.
- Bake-time check against true skinning on every surface, on frames and
  between them. Honours `Skeleton3D.motion_scale`. Half-float textures,
  switching to full float when a large character needs it.
- One mesh per variant, one surface per material (`merge`).
- Pose-aware simplifier for far meshes with exact triangle targets; never
  mixes UV islands.
- Cell or per-member culling, with an optional native core (C++).
- Promotion of the nearest members to real scenes.
- `MobBudget`: update-rate scheduler for real skeletons.
- `MobBatch`: direct mode for games with their own packer.
- Checks: headless suite and a GPU comparison against the engine's skinning,
  on a test mannequin and on two real characters.

Known gaps: no macOS, mobile or web binaries yet; one clip plus a crossfade per member (no
blend trees or masks).
